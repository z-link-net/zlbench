//! 压测环境元数据采集（P3-1：可复现性）。
//!
//! 一份性能报告如果缺 run_id / git sha / CPU 型号 / 内核版本 / sysctl / 节点列表，
//! 就没法和下一次运行对上号——同一台机器换个 `somaxconn` 就能差 30% QPS。
//! 这里只做本机只读采集：读不到就留空，绝不用默认值伪装成"已采集"。
const std = @import("std");
const time = @import("time.zig");
const build_options = @import("build_options");
const os_paths = @import("../os_paths.zig");

/// Prometheus 文本格式标签值转义：反斜杠/双引号/换行必须转义，否则破坏 exposition 解析。
/// buf 不足返回 null（fail-closed，绝不写出非法标签）。
fn promEsc(buf: []u8, v: []const u8) ?[]const u8 {
    var i: usize = 0;
    for (v) |ch| {
        var piece: ?[]const u8 = null;
        switch (ch) {
            '\\' => piece = "\\\\",
            '"' => piece = "\\\"",
            '\n' => piece = "\\n",
            '\r' => piece = "\\r",
            else => {},
        }
        if (piece) |e| {
            if (i + e.len > buf.len) return null;
            @memcpy(buf[i..][0..e.len], e);
            i += e.len;
        } else {
            if (i + 1 > buf.len) return null;
            buf[i] = ch;
            i += 1;
        }
    }
    return buf[0..i];
}

/// 定长字符串容器：Environment 会被整体按值传递/移动，用切片会长悬垂，
/// 因此统一用定长缓冲 + 长度（移动后仍是自包含的）。
pub const Str = struct {
    buf: [160]u8 = [_]u8{0} ** 160,
    len: usize = 0,

    pub fn slice(self: *const Str) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn set(self: *Str, s: []const u8) void {
        const trimmed = std.mem.trim(u8, s, " \t\r\n");
        const n = @min(trimmed.len, self.buf.len);
        for (trimmed[0..n], 0..) |ch, i| {
            // 这三个值最终会进 JSON / Prometheus label / CSV：裸控制字符（如
            // ip_local_port_range 的 "32768\t60999"）会让 JSON 解析失败，
            // 引号和反斜杠会破坏 Prometheus 的 label 语法，一律退化为空格。
            self.buf[i] = if (ch < 0x20 or ch == 0x22 or ch == 0x5C) ' ' else ch;
        }
        self.len = n;
    }

    pub fn setFormat(self: *Str, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.buf, fmt, args) catch {
            self.len = self.buf.len;
            return;
        };
        self.len = s.len;
    }
};

const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("errno.h");
    @cInclude("unistd.h");
    @cInclude("stdlib.h");
});

pub fn executableSha256() ?[64]u8 {
    const fd = c.open(os_paths.proc_self_exe, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n < 0 and std.c._errno().* == c.EINTR) continue;
        if (n < 0) return null;
        if (n == 0) break;
        hash.update(buf[0..@intCast(n)]);
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

fn readFileInto(path: []const u8, out: []u8) []const u8 {
    var path_buf: [256]u8 = undefined;
    const p_z = std.fmt.bufPrintZ(&path_buf, "{s}", .{path}) catch return "";
    const fd = c.open(p_z.ptr, c.O_RDONLY);
    if (fd < 0) return "";
    defer _ = c.close(fd);
    const n = c.read(fd, out.ptr, out.len);
    if (n <= 0) return "";
    return out[0..@intCast(n)];
}

/// 读单值文件（/proc/sys/* 与 /proc/sys/kernel/*）的首行
fn readValue(path: []const u8, dst: *Str) void {
    var buf: [256]u8 = undefined;
    const text = readFileInto(path, &buf);
    if (text.len == 0) return;
    const line = if (std.mem.indexOfScalar(u8, text, '\n')) |i| text[0..i] else text;
    dst.set(line);
}

fn readU64(path: []const u8) u64 {
    var s = Str{};
    readValue(path, &s);
    return std.fmt.parseInt(u64, s.slice(), 10) catch 0;
}

/// /proc/cpuinfo 的 "model name"；ARM 上退化为 "Hardware"/"Processor"。
fn readCpuModel(dst: *Str) void {
    var buf: [8192]u8 = undefined;
    const text = readFileInto(os_paths.proc_cpuinfo, &buf);
    if (text.len == 0) {
        dst.set("unknown");
        return;
    }
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        if (std.mem.eql(u8, key, "model name") or std.mem.eql(u8, key, "Hardware") or std.mem.eql(u8, key, "Processor")) {
            dst.set(line[colon + 1 ..]);
            return;
        }
    }
    dst.set("unknown");
}

fn readMemTotalKb() u64 {
    var buf: [8192]u8 = undefined;
    const text = readFileInto(os_paths.proc_meminfo, &buf);
    if (text.len == 0) return 0;
    const idx = std.mem.indexOf(u8, text, "MemTotal:") orelse return 0;
    var i = idx + "MemTotal:".len;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    const start = i;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') i += 1;
    if (i == start) return 0;
    return std.fmt.parseInt(u64, text[start..i], 10) catch 0;
}

/// 日历年月日时分秒（UTC）。用 civil_from_days 手算，避免为时间戳引入 libc 时区依赖。
fn formatUtc(ns: u64, out: []u8) []const u8 {
    const secs: i64 = @intCast(ns / std.time.ns_per_s);
    const days: i64 = @divFloor(secs, 86_400);
    const rem: i64 = @mod(secs, 86_400);
    const z = days + 719_468;
    const era = @divFloor(z, 146_097);
    const doe = z - era * 146_097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36_524) - @divFloor(doe, 146_096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = mp + (if (mp < 10) @as(i64, 3) else -9);
    const year = y + (if (m <= 2) @as(i64, 1) else 0);
    return std.fmt.bufPrint(out, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        @as(u32, @intCast(year)),
        @as(u32, @intCast(m)),
        @as(u32, @intCast(d)),
        @as(u32, @intCast(@divFloor(rem, 3600))),
        @as(u32, @intCast(@divFloor(@mod(rem, 3600), 60))),
        @as(u32, @intCast(@mod(rem, 60))),
    }) catch "";
}

fn envOr(name: []const u8, dst: *Str) bool {
    var name_z: [64]u8 = undefined;
    const nz = std.fmt.bufPrintZ(&name_z, "{s}", .{name}) catch return false;
    const v = c.getenv(nz.ptr) orelse return false;
    const s = std.mem.span(v);
    if (s.len == 0) return false;
    dst.set(s);
    return true;
}

/// 一次运行的可复现快照。`run_id` 让日志、报告、soak 采样、Prometheus 序列能对齐。
pub const Environment = struct {
    run_id: Str = .{},
    timestamp_utc: Str = .{},
    version: Str = .{},
    git_sha: Str = .{},
    /// 被测系统代码版本（SUT），由 ZLBENCH_SUT_SHA 注入；跨仓库联动排查用
    sut_sha: Str = .{},
    host: Str = .{},
    kernel: Str = .{},
    cpu_model: Str = .{},
    cpu_count: usize = 0,
    mem_total_kb: u64 = 0,
    somaxconn: u64 = 0,
    tcp_max_syn_backlog: u64 = 0,
    netdev_max_backlog: u64 = 0,
    rmem_max_kb: u64 = 0,
    wmem_max_kb: u64 = 0,
    ip_local_port_range: Str = .{},
    tcp_tw_reuse: u64 = 0,
    /// 发压节点列表（分布式时为全部 endpoint，单机为 "local"）
    nodes: Str = .{},
    protocol: Str = .{},
    /// 保留字段：用于未来注入随机化种子（当前引擎无随机化参数，仍记录以便复现）
    seed: u64 = 0,

    pub fn capture(protocol: []const u8, nodes: []const u8, seed: u64) Environment {
        var env = Environment{};
        env.version.set(build_options.version);
        env.git_sha.set(build_options.git_sha);
        _ = envOr("ZLBENCH_SUT_SHA", &env.sut_sha);
        env.protocol.set(protocol);
        env.nodes.set(if (nodes.len > 0) nodes else "local");
        env.seed = seed;

        const wall = time.wallNs();
        var ts_buf: [32]u8 = undefined;
        env.timestamp_utc.set(formatUtc(wall, &ts_buf));

        // run_id = 墙钟毫秒(16hex) + pid(6hex)：同一秒内多次运行也不冲突，
        // 不引入随机数，出问题时可从日志反推时间点。
        env.run_id.setFormat("{x:0>12}{x:0>6}", .{ wall / std.time.ns_per_ms, @as(u32, @intCast(std.c.getpid())) });

        readValue(os_paths.proc_sys_kernel_hostname, &env.host);
        readValue(os_paths.proc_sys_kernel_osrelease, &env.kernel);
        readCpuModel(&env.cpu_model);
        env.cpu_count = std.Thread.getCpuCount() catch 0;
        env.mem_total_kb = readMemTotalKb();

        env.somaxconn = readU64(os_paths.proc_sys_net_core_somaxconn);
        env.tcp_max_syn_backlog = readU64(os_paths.proc_sys_net_ipv4_tcp_max_syn_backlog);
        env.netdev_max_backlog = readU64(os_paths.proc_sys_net_core_netdev_max_backlog);
        env.rmem_max_kb = readU64(os_paths.proc_sys_net_core_rmem_max) / 1024;
        env.wmem_max_kb = readU64(os_paths.proc_sys_net_core_wmem_max) / 1024;
        readValue(os_paths.proc_sys_net_ipv4_ip_local_port_range, &env.ip_local_port_range);
        env.tcp_tw_reuse = readU64(os_paths.proc_sys_net_ipv4_tcp_tw_reuse);
        return env;
    }

    /// 单行 JSON（用于嵌进 run 报告的 environment 段）
    pub fn toJson(self: *const Environment, out: []u8) []const u8 {
        return std.fmt.bufPrint(out,
            \\{{"run_id":"{s}","timestamp":"{s}","version":"{s}","git_sha":"{s}","sut_sha":"{s}","host":"{s}","kernel":"{s}","cpu_model":"{s}","cpu_count":{d},"mem_total_kb":{d},"somaxconn":{d},"tcp_max_syn_backlog":{d},"netdev_max_backlog":{d},"rmem_max_kb":{d},"wmem_max_kb":{d},"ip_local_port_range":"{s}","tcp_tw_reuse":{d},"nodes":"{s}","protocol":"{s}","seed":{d}}}
        , .{
            self.run_id.slice(),
            self.timestamp_utc.slice(),
            self.version.slice(),
            self.git_sha.slice(),
            self.sut_sha.slice(),
            self.host.slice(),
            self.kernel.slice(),
            self.cpu_model.slice(),
            self.cpu_count,
            self.mem_total_kb,
            self.somaxconn,
            self.tcp_max_syn_backlog,
            self.netdev_max_backlog,
            self.rmem_max_kb,
            self.wmem_max_kb,
            self.ip_local_port_range.slice(),
            self.tcp_tw_reuse,
            self.nodes.slice(),
            self.protocol.slice(),
            self.seed,
        }) catch "{}";
    }

    /// Prometheus info 指标：值恒为 1，全部信息放在 label 上（Grafana 里可直接做
    /// `zlbench_build_info` 的 join，定位"哪次升级后 P99 变差"）。
    pub fn writePrometheus(self: *const Environment, writer: anytype) !void {
        var hb: [512]u8 = undefined;
        var kb: [512]u8 = undefined;
        var cb: [512]u8 = undefined;
        var ib: [512]u8 = undefined;
        const eh = promEsc(&hb, self.host.slice()) orelse return error.LabelTooLong;
        const ek = promEsc(&kb, self.kernel.slice()) orelse return error.LabelTooLong;
        const ec = promEsc(&cb, self.cpu_model.slice()) orelse return error.LabelTooLong;
        const eip = promEsc(&ib, self.ip_local_port_range.slice()) orelse return error.LabelTooLong;
        try writer.print(
            \\# HELP zlbench_build_info Build and host identity of this run (value is always 1)
            \\# TYPE zlbench_build_info gauge
            \\zlbench_build_info{{version="{s}",git_sha="{s}",host="{s}",kernel="{s}",cpu_model="{s}",run_id="{s}"}} 1
            \\
            \\# HELP zlbench_host_info Host sizing and socket-kernel tunables of the load generator
            \\# TYPE zlbench_host_info gauge
            \\zlbench_host_info{{run_id="{s}",cpu_count="{d}",mem_total_kb="{d}",somaxconn="{d}",tcp_max_syn_backlog="{d}",netdev_max_backlog="{d}",rmem_max_kb="{d}",wmem_max_kb="{d}",ip_local_port_range="{s}"}} 1
            \\
        , .{
            self.version.slice(),
            self.git_sha.slice(),
            eh,
            ek,
            ec,
            self.run_id.slice(),
            self.run_id.slice(),
            self.cpu_count,
            self.mem_total_kb,
            self.somaxconn,
            self.tcp_max_syn_backlog,
            self.netdev_max_backlog,
            self.rmem_max_kb,
            self.wmem_max_kb,
            eip,
        });
    }
};

test "environ: environment capture fills run_id, timestamp and host identity" {
    const env = Environment.capture("h1", "10.0.0.1,10.0.0.2", 12345);
    try std.testing.expect(env.run_id.slice().len >= 16);
    try std.testing.expectEqual(@as(usize, 20), env.timestamp_utc.slice().len); // YYYY-MM-DDTHH:MM:SSZ
    try std.testing.expect(env.timestamp_utc.slice()[4] == '-');
    try std.testing.expect(env.timestamp_utc.slice()[10] == 'T');
    try std.testing.expectEqualStrings("h1", env.protocol.slice());
    try std.testing.expectEqualStrings("10.0.0.1,10.0.0.2", env.nodes.slice());
    try std.testing.expectEqual(@as(u64, 12345), env.seed);
    try std.testing.expect(env.cpu_count >= 1);

    var buf: [1024]u8 = undefined;
    const json = env.toJson(&buf);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"run_id\":\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"cpu_model\":\"") != null);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("host") != null);
    try std.testing.expect(parsed.value.object.get("somaxconn") != null);
}

test "environ: formatUtc matches known epoch" {
    var buf: [32]u8 = undefined;
    // 2026-10-26T00:00:00Z
    const ns: u64 = 1_792_972_800 * std.time.ns_per_s;
    try std.testing.expectEqualStrings("2026-10-26T00:00:00Z", formatUtc(ns, &buf));
}
