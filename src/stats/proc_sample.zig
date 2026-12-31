//! 发压进程自身资源快照：RSS、CPU、fd 与重传等。
const std = @import("std");
const affinity = @import("affinity.zig");
const os_paths = @import("../os_paths.zig");

const c = @cImport({
    @cInclude("dirent.h");
    @cInclude("fcntl.h");
    @cInclude("sys/resource.h");
    @cInclude("unistd.h");
});

/// 发压机自身（zlbench 进程）的资源占用快照。
///
/// 存在的理由：客户端先撞墙时，服务端指标看起来完全正常——QPS 不再上升、
/// p99 却"变好"了，因为请求根本没发出去。所有字段都来自 /proc，
/// 读取失败返回 0（调用方必须把 0 当作"本项不可用"，不能当作真实值参与门禁）。
pub const ClientSample = struct {
    /// 进程常驻内存（KB）
    rss_kb: u64 = 0,
    /// 进程打开的 fd 数
    fds: u64 = 0,
    /// 自上一样本以来的进程 CPU 占用，100 = 占满 1 核
    cpu_pct: f64 = 0,
    /// 自上一样本以来消耗的 CPU 时间（clock tick），多进程汇总用
    cpu_ticks_delta: u64 = 0,
    /// /proc/net/softnet_stat 的 drop 累计值（所有 CPU 求和）
    softnet_drops: u64 = 0,
    /// /proc/net/snmp 的 RetransSegs 累计值
    retrans_segs: u64 = 0,
};

/// 读取 /proc 文件到 `buf`，失败返回空切片（不区分错误种类：采样是旁路，
/// 任何一次读失败都不应该打断压测）。
fn readFile(path: [*:0]const u8, buf: []u8) []const u8 {
    const fd = c.open(path, c.O_RDONLY);
    if (fd < 0) return buf[0..0];
    defer _ = c.close(fd);
    const n = c.read(fd, buf.ptr, buf.len);
    if (n <= 0) return buf[0..0];
    return buf[0..@as(usize, @intCast(n))];
}

fn parseLeadingU64(text: []const u8) u64 {
    var i: usize = 0;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    const start = i;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') i += 1;
    if (i == start) return 0;
    return std.fmt.parseInt(u64, text[start..i], 10) catch 0;
}

/// 解析 /proc/self/status 的 VmRSS（KB）。
pub fn parseVmRssKb(text: []const u8) u64 {
    const idx = std.mem.indexOf(u8, text, "VmRSS:") orelse return 0;
    return parseLeadingU64(text[idx + "VmRSS:".len ..]);
}

/// 解析 /proc/self/stat 的 utime+stime（第 14、15 字段）。
/// comm 字段可能包含空格与括号，所以必须从最后一个 ')' 之后开始数。
pub fn parseStatTicks(text: []const u8) u64 {
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return 0;
    var it = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    var field: usize = 3; // ')' 之后第一个 token 是第 3 字段（state）
    var ticks: u64 = 0;
    while (it.next()) |tok| : (field += 1) {
        if (field == 14 or field == 15) ticks += std.fmt.parseInt(u64, tok, 10) catch 0;
        if (field >= 15) break;
    }
    return ticks;
}

/// 解析 /proc/net/softnet_stat：每行前两列是 processed / dropped（十六进制）。
/// dropped 增长说明软中断/backlog 已满，包在协议栈入口被丢弃。
pub fn parseSoftnetDrops(text: []const u8) u64 {
    var total: u64 = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        _ = it.next() orelse continue;
        const dropped = it.next() orelse continue;
        total += std.fmt.parseInt(u64, dropped, 16) catch 0;
    }
    return total;
}

/// 解析 /proc/net/snmp 的 Tcp 段：文件是"表头一行 + 值一行"的双行格式，
/// 必须按表头定位 RetransSegs 列，硬编码列号会在内核加字段时静默错位。
pub fn parseRetransSegs(text: []const u8) u64 {
    var col: ?usize = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "Tcp:")) continue;
        const rest = line["Tcp:".len..];
        var it = std.mem.tokenizeScalar(u8, rest, ' ');
        if (col == null) {
            var i: usize = 0;
            while (it.next()) |tok| : (i += 1) {
                if (std.mem.eql(u8, tok, "RetransSegs")) {
                    col = i;
                    break;
                }
            }
            continue;
        }
        var i: usize = 0;
        while (it.next()) |tok| : (i += 1) {
            if (i == col.?) return std.fmt.parseInt(u64, tok, 10) catch 0;
        }
        return 0;
    }
    return 0;
}

/// 当前进程的 RLIMIT_NOFILE 软限制（0 = 读取失败）。
/// 客户端压到 fd 上限时表现为"QPS 不再涨 + connect 报 EMFILE"，
/// 有了分母才能把"用了 1000 个 fd"判成饱和还是正常。
pub fn fdLimit() u64 {
    var lim: c.struct_rlimit = undefined;
    if (c.getrlimit(c.RLIMIT_NOFILE, &lim) != 0) return 0;
    if (lim.rlim_cur == c.RLIM_INFINITY) return 0;
    return @intCast(lim.rlim_cur);
}

/// 便捷入口：读一次 /proc/self/status 的 VmRSS（KB）。失败返回 0。
pub fn readRssKb() u64 {
    var buf: [16384]u8 = undefined;
    return parseVmRssKb(readFile(os_paths.proc_self_status, &buf));
}

/// 统计 /proc/self/fd 条目数（扣除 opendir 自身的目录句柄）。
pub fn countOpenFds() u64 {
    const dir = c.opendir(os_paths.proc_self_fd_dir);
    if (dir == null) return 0;
    defer _ = c.closedir(dir.?);

    var n: u64 = 0;
    while (c.readdir(dir.?)) |ent| {
        // C 导入把 d_name 视为 [256]u8，统一下标退化为字节指针（只用于跳过 "." / ".."）
        const name: [*]const u8 = @ptrCast(&ent.*.d_name);
        if (name[0] == '.') continue;
        n += 1;
    }
    return if (n > 0) n - 1 else 0;
}

fn clockTicks() f64 {
    const hz = c.sysconf(c._SC_CLK_TCK);
    if (hz <= 0) return 100.0;
    return @floatFromInt(hz);
}

/// 采样器：CPU% 是差分量，必须记住上一次的 CPU tick 累计值。
pub const Sampler = struct {
    prev_ticks: u64 = 0,
    /// 进程 affinity 允许使用的逻辑核数。
    cores: f64 = 1,

    pub fn init() Sampler {
        var self = Sampler{};
        if (affinity.availableCount()) |n| {
            self.cores = @floatFromInt(n);
            return self;
        }
        const n = c.sysconf(c._SC_NPROCESSORS_ONLN);
        if (n > 0) self.cores = @floatFromInt(n);
        return self;
    }

    /// `interval_s` 用于把 tick 增量折算成百分比（只影响本进程口径，不涉及内核状态）。
    pub fn sample(self: *Sampler, interval_s: f64) ClientSample {
        var out = ClientSample{};
        var buf: [16384]u8 = undefined;

        out.rss_kb = parseVmRssKb(readFile(os_paths.proc_self_status, &buf));
        out.fds = countOpenFds();

        const ticks = parseStatTicks(readFile(os_paths.proc_self_stat, &buf));
        if (self.prev_ticks != 0 and ticks >= self.prev_ticks and interval_s > 0) {
            const delta = ticks - self.prev_ticks;
            out.cpu_ticks_delta = delta;
            out.cpu_pct = (@as(f64, @floatFromInt(delta)) / clockTicks()) / interval_s * 100.0;
        }
        self.prev_ticks = ticks;

        out.softnet_drops = parseSoftnetDrops(readFile(os_paths.proc_net_softnet_stat, &buf));
        out.retrans_segs = parseRetransSegs(readFile(os_paths.proc_net_snmp, &buf));
        return out;
    }
};

test "proc_sample: parseVmRssKb reads the VmRSS field only" {
    const text =
        \\Name:   zlbench
        \\VmPeak:   100000 kB
        \\VmRSS:     41000 kB
        \\Threads: 8
    ;
    try std.testing.expectEqual(@as(u64, 41000), parseVmRssKb(text));
    try std.testing.expectEqual(@as(u64, 0), parseVmRssKb("no such field"));
}

test "proc_sample: parseStatTicks sums utime and stime after the comm field" {
    // comm 里带空格和括号也不能影响字段计数
    const text = "1234 (zl bench) S 1 1234 1234 0 -1 4194304 100 0 0 0 7 5 0 0 20 0 1 0 100 200 300";
    try std.testing.expectEqual(@as(u64, 12), parseStatTicks(text));
}

test "proc_sample: parseSoftnetDrops sums the second hex column per cpu" {
    const text =
        \\0000001a 00000003 00000000 00000000
        \\000000ff 00000002 00000000 00000001
    ;
    try std.testing.expectEqual(@as(u64, 5), parseSoftnetDrops(text));
}

test "proc_sample: parseRetransSegs locates the column from the Tcp header" {
    const text =
        \\Tcp: RtoAlgorithm RtoMin RtoMax MaxConn ActiveOpens PassiveOpens AttemptFails EstabResets CurrEstab InSegs OutSegs RetransSegs InErrs OutRsts InCsumErrors
        \\Tcp: 1 200 120000 -1 10 20 0 0 5 1000 2000 43 0 0 0
        \\Udp: InDatagrams NoPorts InErrors OutDatagrams RcvbufErrors SndbufErrors InCsumErrors IgnoredMulti
        \\Udp: 1 2 3 4 5 6 7 8
    ;
    try std.testing.expectEqual(@as(u64, 43), parseRetransSegs(text));
}

test "proc_sample: Sampler returns live process metrics" {
    var sampler = Sampler.init();
    _ = sampler.sample(1.0);
    const s = sampler.sample(1.0);
    try std.testing.expect(s.rss_kb > 0);
    try std.testing.expect(s.fds > 0);
}
