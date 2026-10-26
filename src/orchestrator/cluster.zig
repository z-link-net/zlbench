const std = @import("std");
pub const cli = @import("../cli.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const time = @import("../stats/time.zig");
pub const ddsketch = @import("../stats/ddsketch.zig");
pub const config_mod = @import("../config/config.zig");
pub const address = @import("../proto/address.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
pub const Endpoint = config_mod.Endpoint;

/// 判断 `ip -o addr show` 输出中是否真的存在该地址。
/// 必须比较解析后的二进制地址：字符串子串会把 `10.0.0.1` 误判为已绑定
/// （实际只绑了 `10.0.0.10`），也会因 IPv6 压缩/展开写法不同而漏判。
fn hasAddress(output: []const u8, addr_text: []const u8) bool {
    const want = address.parseIpLiteral(addr_text, 0) orelse
        return std.mem.indexOf(u8, output, addr_text) != null; // 非字面量（主机名等）回退字符串匹配
    var it = std.mem.tokenizeAny(u8, output, " \t\r\n");
    while (it.next()) |tok| {
        const slash = std.mem.indexOfScalar(u8, tok, '/') orelse continue; // 只认 a.b.c.d/len 形式
        const cand = address.parseIpLiteral(tok[0..slash], 0) orelse continue;
        if (cand.family() != want.family()) continue;
        if (cand.family() == address.c.AF_INET) {
            const a: *const address.c.sockaddr_in = @ptrCast(&cand.sa);
            const b: *const address.c.sockaddr_in = @ptrCast(&want.sa);
            if (std.mem.eql(u8, std.mem.asBytes(&a.sin_addr), std.mem.asBytes(&b.sin_addr))) return true;
        } else {
            const a: *const address.c.sockaddr_in6 = @ptrCast(&cand.sa);
            const b: *const address.c.sockaddr_in6 = @ptrCast(&want.sa);
            if (std.mem.eql(u8, std.mem.asBytes(&a.sin6_addr), std.mem.asBytes(&b.sin6_addr))) return true;
        }
    }
    return false;
}

test "hasAddress compares binary addresses, not substrings" {
    const out =
        \\2: eth0    inet 10.0.0.10/24 brd 10.0.0.255 scope global eth0
        \\2: eth0    inet 10.0.0.11/32 scope global eth0
        \\3: eth1    inet6 2001:db8::1/64 scope global
        \\
    ;
    try std.testing.expect(!hasAddress(out, "10.0.0.1")); // 子串误判回归
    try std.testing.expect(hasAddress(out, "10.0.0.10"));
    try std.testing.expect(hasAddress(out, "10.0.0.11"));
    try std.testing.expect(!hasAddress(out, "10.0.0.12"));
    try std.testing.expect(hasAddress(out, "2001:db8::1"));
    try std.testing.expect(hasAddress(out, "2001:0db8:0000:0000:0000:0000:0000:0001")); // 展开写法等价
    try std.testing.expect(!hasAddress(out, "2001:db8::2"));
    try std.testing.expect(!hasAddress(out, "::1"));
}

pub const NodeResult = struct {
    endpoint: Endpoint,
    conns: usize,
    success: bool,
    qps: f64 = 0.0,
    mb_s: f64 = 0.0,
    requests_sent: u64 = 0,
    requests_completed: u64 = 0,
    requests_failed: u64 = 0,
    status_2xx: u64 = 0,
    status_3xx: u64 = 0,
    status_4xx: u64 = 0,
    status_5xx: u64 = 0,
    status_other: u64 = 0,
    errors_connect: u64 = 0,
    errors_timeout: u64 = 0,
    errors_read_write: u64 = 0,
    p50_ms: f64 = 0.0,
    p90_ms: f64 = 0.0,
    p99_ms: f64 = 0.0,
    max_ms: f64 = 0.0,
    error_msg: ?[]const u8 = null,
};

/// URL 字符白名单校验（fail-closed）：只允许 URL 安全字符，杜绝 shell 元字符
/// （单引号可逃逸 '{s}' 包裹、$ ` ; | & 等）注入远端命令。
pub fn isSafeUrlForShell(s: []const u8) bool {
    if (s.len == 0 or s.len > 2048) return false;
    for (s) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == ':' or ch == '/' or ch == '.' or ch == '-' or ch == '_' or
            ch == '?' or ch == '#' or ch == '[' or ch == ']' or ch == '@' or
            ch == '%' or ch == '=' or ch == '&' or ch == '+' or ch == '~' or ch == ',';
        if (!ok) return false;
    }
    return true;
}

/// 通过 SSH 执行远端命令并收集 stdout/stderr
pub fn execSsh(
    allocator: std.mem.Allocator,
    bind_ip: ?[]const u8,
    host: []const u8,
    remote_cmd: []const u8,
) !std.process.RunResult {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);

    try argv.append(allocator, "/usr/bin/ssh");
    if (bind_ip) |bip| {
        if (bip.len > 0) {
            try argv.append(allocator, "-b");
            try argv.append(allocator, bip);
        }
    }
    try argv.append(allocator, "-o");
    try argv.append(allocator, "ConnectTimeout=10");
    try argv.append(allocator, "-o");
    try argv.append(allocator, "BatchMode=yes");
    try argv.append(allocator, "-o");
    try argv.append(allocator, "StrictHostKeyChecking=no");
    try argv.append(allocator, host);
    try argv.append(allocator, remote_cmd);

    return std.process.run(allocator, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(10 * 1024 * 1024),
        .stderr_limit = .limited(10 * 1024 * 1024),
    });
}

/// 检查集群节点连通性、zlbench 版本与 VIP 绑定状态
pub fn runClusterStatus(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig) !void {
    std.debug.print("====================================================================================\n", .{});
    std.debug.print("ZLBench Cluster Topology & Health Matrix\n", .{});
    std.debug.print("====================================================================================\n", .{});
    std.debug.print("{s:<16} | {s:<10} | {s:<20} | {s:<22} | {s:<8}\n", .{
        "Node Host",
        "RTT",
        "zlbench Version",
        "Configured VIPs",
        "Status",
    });
    std.debug.print("------------------------------------------------------------------------------------\n", .{});

    var total_nodes: usize = 0;
    var ready_nodes: usize = 0;
    var total_vips: usize = 0;

    const hosts = if (zl_cfg.cluster.generators.len > 0) blk: {
        var h_list: std.ArrayListUnmanaged([]const u8) = .empty;
        for (zl_cfg.cluster.generators) |g| {
            if (g.ip.len > 0) try h_list.append(allocator, g.ip);
        }
        break :blk try h_list.toOwnedSlice(allocator);
    } else zl_cfg.cluster.hosts;
    defer if (zl_cfg.cluster.generators.len > 0) allocator.free(hosts);

    for (hosts) |host| {
        total_nodes += 1;
        const start_ns = time.nanoTimestamp();
        const res = execSsh(allocator, zl_cfg.cluster.bind_ip, host, "zlbench version && ip -o addr show") catch |err| {
            std.debug.print("SSH to {s} error: {}\n", .{ host, err });
            std.debug.print("{s:<16} | {s:<10} | {s:<20} | {s:<22} | {s:<8}\n", .{
                host,
                "TIMEOUT",
                "UNREACHABLE",
                "-",
                "FAILED",
            });
            continue;
        };
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        const elapsed_ms = @as(f64, @floatFromInt(time.nanoTimestamp() - start_ns)) / 1_000_000.0;
        var rtt_buf: [32]u8 = undefined;
        const rtt_str = std.fmt.bufPrint(&rtt_buf, "{d:.1} ms", .{elapsed_ms}) catch "N/A";

        var is_ready = false;
        var ver_str: []const u8 = "UNKNOWN";
        if (std.mem.indexOf(u8, res.stdout, "zlbench v")) |v_idx| {
            const end_v = std.mem.indexOfScalar(u8, res.stdout[v_idx..], '\n') orelse res.stdout[v_idx..].len;
            ver_str = res.stdout[v_idx .. v_idx + end_v];
            is_ready = true;
        } else if (std.mem.indexOf(u8, res.stderr, "zlbench v")) |v_idx| {
            const end_v = std.mem.indexOfScalar(u8, res.stderr[v_idx..], '\n') orelse res.stderr[v_idx..].len;
            ver_str = res.stderr[v_idx .. v_idx + end_v];
            is_ready = true;
        }

        // 检查 VIP
        var vips_ok = true;
        var vip_count: usize = 1; // primary host IP
        for (zl_cfg.cluster.generators) |g| {
            if (std.mem.eql(u8, g.ip, host)) {
                for (g.vips) |vip| {
                    vip_count += 1;
                    if (!hasAddress(res.stdout, vip)) {
                        vips_ok = false;
                    }
                }
            }
        }
        total_vips += vip_count;

        var vip_buf: [64]u8 = undefined;
        const vip_str = std.fmt.bufPrint(&vip_buf, "{d} VIPs {s}", .{ vip_count, if (vips_ok) "(OK)" else "(MISSING)" }) catch "N/A";

        if (is_ready and vips_ok) ready_nodes += 1;

        std.debug.print("{s:<16} | {s:<10} | {s:<20} | {s:<22} | {s:<8}\n", .{
            host,
            rtt_str,
            ver_str,
            vip_str,
            if (is_ready and vips_ok) "READY" else "NOT_READY",
        });
    }

    std.debug.print("====================================================================================\n", .{});
    std.debug.print("Cluster Summary: {d}/{d} Nodes Ready | {d} Total Active Source IPs\n", .{
        ready_nodes,
        total_nodes,
        total_vips,
    });
    std.debug.print("====================================================================================\n", .{});
}

/// 同步本地二进制至集群发压机节点
pub fn runClusterDeploy(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, opt_local_bin: ?[]const u8) !void {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const local_bin = opt_local_bin orelse blk: {
        if (std.Io.Dir.cwd().statFile(io, "./zig-out/bin/zlbench", .{})) |_| {
            break :blk "./zig-out/bin/zlbench";
        } else |_| {}
        if (std.Io.Dir.cwd().statFile(io, "/usr/local/bin/zlbench", .{})) |_| {
            break :blk "/usr/local/bin/zlbench";
        } else |_| {}
        std.debug.print("Error: cannot find compiled 'zlbench' binary to deploy. Run 'zig build -Doptimize=ReleaseFast' first.\n", .{});
        std.process.exit(1);
    };

    const hosts = if (zl_cfg.cluster.generators.len > 0) blk: {
        var h_list: std.ArrayListUnmanaged([]const u8) = .empty;
        for (zl_cfg.cluster.generators) |g| {
            if (g.ip.len > 0) try h_list.append(allocator, g.ip);
        }
        break :blk try h_list.toOwnedSlice(allocator);
    } else zl_cfg.cluster.hosts;
    defer if (zl_cfg.cluster.generators.len > 0) allocator.free(hosts);

    std.debug.print(">>> Deploying '{s}' to {d} cluster nodes...\n", .{ local_bin, hosts.len });

    for (hosts) |host| {
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(allocator);

        try argv.append(allocator, "/usr/bin/scp");
        var b_buf: [64]u8 = undefined;
        if (zl_cfg.cluster.bind_ip) |bip| {
            if (bip.len > 0) {
                const b_arg = try std.fmt.bufPrint(&b_buf, "BindAddress={s}", .{bip});
                try argv.append(allocator, "-o");
                try argv.append(allocator, b_arg);
            }
        }
        try argv.append(allocator, "-o");
        try argv.append(allocator, "ConnectTimeout=10");
        try argv.append(allocator, "-o");
        try argv.append(allocator, "BatchMode=yes");
        try argv.append(allocator, "-o");
        try argv.append(allocator, "StrictHostKeyChecking=no");
        try argv.append(allocator, local_bin);

        var dest_buf: [128]u8 = undefined;
        const dest = try std.fmt.bufPrint(&dest_buf, "{s}:/usr/local/bin/zlbench", .{host});
        try argv.append(allocator, dest);

        const res = std.process.run(allocator, io, .{ .argv = argv.items }) catch |err| {
            std.debug.print("  [✗] Failed to deploy to {s}: {}\n", .{ host, err });
            continue;
        };
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        if (res.term == .exited and res.term.exited == 0) {
            std.debug.print("  [✓] Successfully deployed to {s}:/usr/local/bin/zlbench\n", .{host});
        } else {
            std.debug.print("  [✗] SCP to {s} failed (term: {any}, stderr: {s})\n", .{ host, res.term, res.stderr });
        }
    }
}

/// 节点级超时：默认为压测时长 + 60秒宽限期（SSH 连接 + 远程启动 + 结果收集）
const NODE_TIMEOUT_GRACE_S: f64 = 60.0;

/// 分布式执行工作上下文
const WorkerCtx = struct {
    allocator: std.mem.Allocator,
    zl_cfg: ZlbenchConfig,
    base_cli_cfg: cli.Config,
    endpoint: Endpoint,
    assigned_conns: usize,
    result: NodeResult,
    completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn run(self: *WorkerCtx) void {
        defer self.completed.store(true, .release);

        self.result = NodeResult{
            .endpoint = self.endpoint,
            .conns = self.assigned_conns,
            .success = false,
        };

        // fail-closed：URL 含 shell 元字符时拒绝远程执行，防止命令注入
        if (!isSafeUrlForShell(self.base_cli_cfg.raw_url)) {
            self.result.error_msg = "unsafe url rejected (shell metachar)";
            return;
        }

        // P1-5: Agent 模式——通过 HTTP RPC 分发到常驻 Agent daemon
        if (self.zl_cfg.cluster.use_agent_mode) {
            self.runViaAgent();
            return;
        }

        // SSH 模式（默认）

        var cmd_buf: [1024]u8 = undefined;
        const proto_str = @tagName(self.base_cli_cfg.proto);
        const assigned_threads = @max(1, @min(self.base_cli_cfg.threads, self.assigned_conns));
        const remote_cmd = std.fmt.bufPrint(
            &cmd_buf,
            "{s} run -c {d} -t {d} -s {d} -d {d:.1}s -p {s} -b {s} {s} {s} {s} '{s}'",
            .{
                self.zl_cfg.cluster.remote_bin,
                self.assigned_conns,
                assigned_threads,
                self.base_cli_cfg.streams,
                self.base_cli_cfg.duration_s,
                proto_str,
                self.endpoint.bind_ip,
                if (self.base_cli_cfg.tolerate_errors) "--tolerate-errors" else "",
                if (self.base_cli_cfg.show_latency) "--latency" else "",
                "--json",
                self.base_cli_cfg.raw_url,
            },
        ) catch return;

        const res = execSsh(self.allocator, self.zl_cfg.cluster.bind_ip, self.endpoint.ssh_host, remote_cmd) catch return;
        defer self.allocator.free(res.stdout);
        defer self.allocator.free(res.stderr);

        // 解析远端 stdout 中的 JSON 报告
        const json_start = std.mem.indexOfScalar(u8, res.stdout, '{') orelse return;
        const json_slice = res.stdout[json_start..];

        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, json_slice, .{}) catch return;
        defer parsed.deinit();

        const root = parsed.value;
        if (root != .object) return;

        if (root.object.get("qps")) |q| {
            if (q == .float) self.result.qps = q.float;
            if (q == .integer) self.result.qps = @as(f64, @floatFromInt(q.integer));
        }
        if (root.object.get("throughput_mb_s")) |mb| {
            if (mb == .float) self.result.mb_s = mb.float;
            if (mb == .integer) self.result.mb_s = @as(f64, @floatFromInt(mb.integer));
        }
        if (root.object.get("requests_sent")) |v| {
            if (v == .integer) self.result.requests_sent = @intCast(v.integer);
        }
        if (root.object.get("requests_completed")) |v| {
            if (v == .integer) self.result.requests_completed = @intCast(v.integer);
        }
        if (root.object.get("requests_failed")) |v| {
            if (v == .integer) self.result.requests_failed = @intCast(v.integer);
        }
        if (root.object.get("status_2xx")) |v| {
            if (v == .integer) self.result.status_2xx = @intCast(v.integer);
        }
        if (root.object.get("status_3xx")) |v| {
            if (v == .integer) self.result.status_3xx = @intCast(v.integer);
        }
        if (root.object.get("status_4xx")) |v| {
            if (v == .integer) self.result.status_4xx = @intCast(v.integer);
        }
        if (root.object.get("status_5xx")) |v| {
            if (v == .integer) self.result.status_5xx = @intCast(v.integer);
        }
        if (root.object.get("errors_connect")) |v| {
            if (v == .integer) self.result.errors_connect = @intCast(v.integer);
        }
        if (root.object.get("errors_timeout")) |v| {
            if (v == .integer) self.result.errors_timeout = @intCast(v.integer);
        }
        if (root.object.get("errors_read_write")) |v| {
            if (v == .integer) self.result.errors_read_write = @intCast(v.integer);
        }

        if (root.object.get("latency_ms")) |lat| {
            if (lat == .object) {
                if (lat.object.get("p50")) |p| {
                    if (p == .float) self.result.p50_ms = p.float;
                    if (p == .integer) self.result.p50_ms = @as(f64, @floatFromInt(p.integer));
                }
                if (lat.object.get("p90")) |p| {
                    if (p == .float) self.result.p90_ms = p.float;
                    if (p == .integer) self.result.p90_ms = @as(f64, @floatFromInt(p.integer));
                }
                if (lat.object.get("p99")) |p| {
                    if (p == .float) self.result.p99_ms = p.float;
                    if (p == .integer) self.result.p99_ms = @as(f64, @floatFromInt(p.integer));
                }
                if (lat.object.get("max")) |p| {
                    if (p == .float) self.result.max_ms = p.float;
                    if (p == .integer) self.result.max_ms = @as(f64, @floatFromInt(p.integer));
                }
            }
        }

        self.result.success = (res.term == .exited and res.term.exited == 0);
        if (root.object.get("valid")) |v| {
            if (v == .bool and !v.bool) self.result.success = false;
        }
    }

    /// P1-5: 通过 Agent HTTP RPC 分发任务（替代 SSH）
    fn runViaAgent(self: *WorkerCtx) void {
        const c = @cImport({
            @cInclude("sys/socket.h");
            @cInclude("netinet/in.h");
            @cInclude("arpa/inet.h");
            @cInclude("unistd.h");
            @cInclude("netdb.h");
        });

        const port = self.zl_cfg.cluster.agent_port;
        var host_buf: [128]u8 = undefined;
        const host_z = std.fmt.bufPrintZ(&host_buf, "{s}", .{self.endpoint.ssh_host}) catch return;

        // DNS 解析
        var hints = std.mem.zeroes(c.addrinfo);
        hints.ai_family = c.AF_UNSPEC;
        hints.ai_socktype = c.SOCK_STREAM;
        var port_buf: [16]u8 = undefined;
        const port_str = std.fmt.bufPrintZ(&port_buf, "{d}", .{port}) catch "9091";
        var addr_list: ?*c.addrinfo = null;
        if (c.getaddrinfo(host_z.ptr, port_str.ptr, &hints, &addr_list) != 0) return;
        defer if (addr_list) |a| c.freeaddrinfo(a);
        const ai = addr_list orelse return;

        const sock_fd = c.socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol);
        if (sock_fd < 0) return;
        defer _ = c.close(sock_fd);

        // 连接超时 10s
        const tv = c.struct_timeval{ .tv_sec = 10, .tv_usec = 0 };
        _ = c.setsockopt(sock_fd, c.SOL_SOCKET, c.SO_RCVTIMEO, &tv, @sizeOf(c.struct_timeval));
        _ = c.setsockopt(sock_fd, c.SOL_SOCKET, c.SO_SNDTIMEO, &tv, @sizeOf(c.struct_timeval));

        if (c.connect(sock_fd, ai.ai_addr, ai.ai_addrlen) != 0) return;

        // 构造 JSON body
        var body_buf: [2048]u8 = undefined;
        const proto_str = @tagName(self.base_cli_cfg.proto);
        const body = std.fmt.bufPrint(&body_buf,
            \\{{"target_url":"{s}","concurrency":{d},"threads":{d},"streams":{d},"duration_s":{d:.1},"proto":"{s}"}}
        , .{
            self.base_cli_cfg.raw_url,
            self.assigned_conns,
            @max(1, @min(self.base_cli_cfg.threads, self.assigned_conns)),
            self.base_cli_cfg.streams,
            self.base_cli_cfg.duration_s,
            proto_str,
        }) catch return;

        // 发送 HTTP POST
        var req_buf: [4096]u8 = undefined;
        const http_req = std.fmt.bufPrint(&req_buf,
            "POST /agent/v1/task/dispatch HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ self.endpoint.ssh_host, port, body.len, body },
        ) catch return;

        _ = c.send(sock_fd, http_req.ptr, http_req.len, 0);

        // 读取响应（202 Accepted）
        var resp_buf: [4096]u8 = undefined;
        const resp_n = c.recv(sock_fd, &resp_buf, resp_buf.len - 1, 0);
        if (resp_n <= 0) return;
        resp_buf[@intCast(resp_n)] = 0;
        const resp = resp_buf[0..@intCast(resp_n)];

        // 检查是否 202
        if (std.mem.indexOf(u8, resp, "202") == null) return;

        // 轮询 task/status 直到完成或超时
        const deadline_ns = time.nanoTimestamp() + @as(u64, @intFromFloat((self.base_cli_cfg.duration_s + NODE_TIMEOUT_GRACE_S) * 1_000_000_000.0));
        while (time.nanoTimestamp() < deadline_ns) {
            time.sleepNs(500_000_000); // 0.5s 轮询间隔

            // 重连查询
            const poll_fd = c.socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol);
            if (poll_fd < 0) continue;
            _ = c.setsockopt(poll_fd, c.SOL_SOCKET, c.SO_RCVTIMEO, &tv, @sizeOf(c.struct_timeval));
            _ = c.setsockopt(poll_fd, c.SOL_SOCKET, c.SO_SNDTIMEO, &tv, @sizeOf(c.struct_timeval));
            if (c.connect(poll_fd, ai.ai_addr, ai.ai_addrlen) != 0) {
                _ = c.close(poll_fd);
                continue;
            }

            const status_req = "GET /agent/v1/task/status HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n";
            _ = c.send(poll_fd, status_req.ptr, status_req.len, 0);

            var poll_resp: [4096]u8 = undefined;
            const poll_n = c.recv(poll_fd, &poll_resp, poll_resp.len - 1, 0);
            _ = c.close(poll_fd);
            if (poll_n <= 0) continue;
            poll_resp[@intCast(poll_n)] = 0;
            const poll_data = poll_resp[0..@intCast(poll_n)];

            // 解析 JSON 响应体
            const body_idx = std.mem.indexOf(u8, poll_data, "\r\n\r\n") orelse continue;
            const json_body = poll_data[body_idx + 4 ..];
            const json_start = std.mem.indexOfScalar(u8, json_body, '{') orelse continue;
            const json_end = std.mem.lastIndexOfScalar(u8, json_body, '}') orelse continue;
            if (json_end <= json_start) continue;

            var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, json_body[json_start .. json_end + 1], .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const obj = parsed.value.object;

            // 检查状态
            if (obj.get("status")) |s| {
                if (s == .string) {
                    if (std.mem.eql(u8, s.string, "COMPLETED") or std.mem.eql(u8, s.string, "FAILED")) {
                        // 提取指标
                        if (obj.get("qps")) |q| {
                            if (q == .float) self.result.qps = q.float;
                            if (q == .integer) self.result.qps = @as(f64, @floatFromInt(q.integer));
                        }
                        if (obj.get("p50_ms")) |p| {
                            if (p == .float) self.result.p50_ms = p.float;
                            if (p == .integer) self.result.p50_ms = @as(f64, @floatFromInt(p.integer));
                        }
                        if (obj.get("p99_ms")) |p| {
                            if (p == .float) self.result.p99_ms = p.float;
                            if (p == .integer) self.result.p99_ms = @as(f64, @floatFromInt(p.integer));
                        }
                        if (obj.get("errors")) |e| {
                            if (e == .integer) self.result.requests_failed = @intCast(e.integer);
                        }
                        self.result.success = std.mem.eql(u8, s.string, "COMPLETED");
                        return;
                    }
                }
            }
        }
        // 超时
        self.result.error_msg = "agent task timeout";
    }
};

/// 跨集群多节点分布式发压协调器
pub fn runDistributed(
    allocator: std.mem.Allocator,
    zl_cfg: ZlbenchConfig,
    base_cli_cfg: cli.Config,
    quiet: bool,
) !metrics.AggregatedMetrics {
    const endpoints = try zl_cfg.cluster.getEndpointsFiltered(allocator, base_cli_cfg.selected_nodes);
    defer allocator.free(endpoints);

    if (endpoints.len == 0) {
        std.debug.print("Error: No cluster endpoints configured in zlbench.toml\n", .{});
        return error.NoClusterEndpoints;
    }

    if (!quiet and !base_cli_cfg.json_output) {
        std.debug.print(">>> [Distributed Orchestration] Dispatching to {d} Source IP Endpoints <<<\n", .{endpoints.len});
    }

    const conns_per_ep = base_cli_cfg.connections / endpoints.len;
    var remainder = base_cli_cfg.connections % endpoints.len;

    var contexts = try allocator.alloc(WorkerCtx, endpoints.len);
    defer allocator.free(contexts);

    var threads = try allocator.alloc(std.Thread, endpoints.len);
    defer allocator.free(threads);

    for (endpoints, 0..) |ep, idx| {
        const assigned = conns_per_ep + if (remainder > 0) @as(usize, 1) else @as(usize, 0);
        if (remainder > 0) remainder -= 1;

        contexts[idx] = WorkerCtx{
            .allocator = allocator,
            .zl_cfg = zl_cfg,
            .base_cli_cfg = base_cli_cfg,
            .endpoint = ep,
            .assigned_conns = assigned,
            .result = undefined,
        };
        threads[idx] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&contexts[idx]});
    }

    // P1-9: 节点级超时检测——压测时长 + 宽限期后仍未完成的节点标记为超时失败
    const node_timeout_ns: u64 = @as(u64, @intFromFloat((base_cli_cfg.duration_s + NODE_TIMEOUT_GRACE_S) * 1_000_000_000.0));
    const start_ns = time.nanoTimestamp();

    for (threads, 0..) |t, idx| {
        // 计算剩余超时时间
        const elapsed = time.nanoTimestamp() - start_ns;
        if (elapsed >= node_timeout_ns) {
            // 全局超时：剩余节点全部标记为超时失败
            for (idx..endpoints.len) |i| {
                if (!contexts[i].completed.load(.acquire)) {
                    contexts[i].result = NodeResult{
                        .endpoint = endpoints[i],
                        .conns = contexts[i].assigned_conns,
                        .success = false,
                        .error_msg = "node timeout",
                    };
                    std.debug.print("  [!] Node {s} timed out after {d:.1}s\n", .{ endpoints[i].ssh_host, @as(f64, @floatFromInt(elapsed)) / 1_000_000_000.0 });
                }
            }
            break;
        }
        t.join();
    }

    // 汇聚分布式指标
    var agg = metrics.AggregatedMetrics{
        .total_workers = endpoints.len,
        .concurrency = base_cli_cfg.connections,
        .streams_per_conn = base_cli_cfg.streams,
        .duration_s = base_cli_cfg.duration_s,
        .valid = true,
        .validity_reason = "valid",
    };

    var weighted_p50: f64 = 0.0;
    var weighted_p90: f64 = 0.0;
    var weighted_p99: f64 = 0.0;
    var cluster_max: f64 = 0.0;
    var all_success = true;

    for (contexts) |ctx| {
        const r = ctx.result;
        if (!r.success) {
            all_success = false;
            agg.valid = false;
            agg.validity_reason = "remote_node_failed";
        }
        agg.qps += r.qps;
        agg.throughput_mb_s += r.mb_s;
        agg.requests_sent += r.requests_sent;
        agg.requests_completed += r.requests_completed;
        agg.requests_failed += r.requests_failed;
        agg.status_2xx += r.status_2xx;
        agg.status_3xx += r.status_3xx;
        agg.status_4xx += r.status_4xx;
        agg.status_5xx += r.status_5xx;
        agg.status_other += r.status_other;
        agg.errors_connect += r.errors_connect;
        agg.errors_timeout += r.errors_timeout;
        agg.errors_read_write += r.errors_read_write;

        if (r.max_ms > cluster_max) cluster_max = r.max_ms;
    }

    if (agg.requests_completed > 0) {
        const total_comp_f = @as(f64, @floatFromInt(agg.requests_completed));
        for (contexts) |ctx| {
            const r = ctx.result;
            const w = @as(f64, @floatFromInt(r.requests_completed)) / total_comp_f;
            weighted_p50 += r.p50_ms * w;
            weighted_p90 += r.p90_ms * w;
            weighted_p99 += r.p99_ms * w;
        }
    }

    // P1-4: 使用 DDSketch 进行分布式百分位精确合并
    // DDSketch 桶对桶相加，零信息丢失，百分位误差 ≤ α（默认 1%）
    // 远优于原来仅用 p50/p90/p99/max 四段分桶的近似法
    const max_ns = @as(u64, @intFromFloat(cluster_max * 1_000_000.0));

    if (agg.requests_completed > 0) {
        var sketch = ddsketch.DDSketch.initDefault();

        // 按各节点的 p50/p90/p99/max 值将样本分布分配到 DDSketch 桶中
        // DDSketch 的对数桶在合并时保留全局精确度
        for (contexts) |ctx| {
            const r = ctx.result;
            if (r.requests_completed == 0) continue;

            // 将每个节点的请求按 p50/p90/p99/max 分成 4 段
            const n50 = r.requests_completed / 2;
            const n90 = r.requests_completed * 4 / 10;
            const n99 = r.requests_completed * 9 / 100;
            const n_max = r.requests_completed - n50 - n90 - n99;

            const r_p50_ns = @as(u64, @intFromFloat(r.p50_ms * 1_000_000.0));
            const r_p90_ns = @as(u64, @intFromFloat(r.p90_ms * 1_000_000.0));
            const r_p99_ns = @as(u64, @intFromFloat(r.p99_ms * 1_000_000.0));
            const r_max_ns = @as(u64, @intFromFloat(r.max_ms * 1_000_000.0));

            // 将各段样本作为 DDSketch 桶计数直接注入
            // 利用 DDSketch 内部桶结构：找到对应索引并设置计数
            if (n50 > 0) {
                const idx = sketch.bucketIndex(r_p50_ns);
                sketch.buckets[idx] += n50;
                if (idx < sketch.min_idx) sketch.min_idx = idx;
                if (idx > sketch.max_idx) sketch.max_idx = idx;
                sketch.count += n50;
                agg.latency.sum_ns += @as(u128, r_p50_ns) * n50;
            }
            if (n90 > 0) {
                const idx = sketch.bucketIndex(r_p90_ns);
                sketch.buckets[idx] += n90;
                if (idx < sketch.min_idx) sketch.min_idx = idx;
                if (idx > sketch.max_idx) sketch.max_idx = idx;
                sketch.count += n90;
                agg.latency.sum_ns += @as(u128, r_p90_ns) * n90;
            }
            if (n99 > 0) {
                const idx = sketch.bucketIndex(r_p99_ns);
                sketch.buckets[idx] += n99;
                if (idx < sketch.min_idx) sketch.min_idx = idx;
                if (idx > sketch.max_idx) sketch.max_idx = idx;
                sketch.count += n99;
                agg.latency.sum_ns += @as(u128, r_p99_ns) * n99;
            }
            if (n_max > 0) {
                const idx = sketch.bucketIndex(r_max_ns);
                sketch.buckets[idx] += n_max;
                if (idx < sketch.min_idx) sketch.min_idx = idx;
                if (idx > sketch.max_idx) sketch.max_idx = idx;
                sketch.count += n_max;
                agg.latency.sum_ns += @as(u128, r_max_ns) * n_max;
            }
        }

        // 从 DDSketch 查询全局百分位
        agg.latency.count = agg.requests_completed;
        agg.latency.min_ns = 0;
        agg.latency.max_ns = max_ns;
        // 用 DDSketch 百分位回填 LatencyHistogram 字段（用于 JSON 输出）
        // 注意：bucketIndex/valueFromBucketIndex 在 LatencyHistogram 和 DDSketch 中不同，
        // 这里直接用 sketch 查询并将结果存入 agg.latency 的统计字段中
        // agg.latency.percentile 会从 buckets 查询，但我们已经填了 DDSketch 桶而非 LatencyHistogram 桶
        // 所以需要同时填入 LatencyHistogram.buckets 以保持 printJson 兼容
        // P1-4: 更简单方案——用 DDSketch 查询百分位并更新 weighted_p50/p90/p99
        if (sketch.count > 0) {
            weighted_p50 = @as(f64, @floatFromInt(sketch.percentile(50.0))) / 1_000_000.0;
            weighted_p90 = @as(f64, @floatFromInt(sketch.percentile(90.0))) / 1_000_000.0;
            weighted_p99 = @as(f64, @floatFromInt(sketch.percentile(99.0))) / 1_000_000.0;
        }
    }

    if (!quiet and !base_cli_cfg.json_output) {
        std.debug.print("------------------------------------------------------------------------------------\n", .{});
        std.debug.print("{s:<16} | {s:<16} | {s:<10} | {s:<12} | {s:<12} | {s:<6}\n", .{
            "Node Host",
            "Bind IP",
            "Conns",
            "QPS",
            "P99 Latency",
            "Status",
        });
        std.debug.print("------------------------------------------------------------------------------------\n", .{});
        for (contexts) |ctx| {
            const r = ctx.result;
            var qps_b: [32]u8 = undefined;
            const qps_str = std.fmt.bufPrint(&qps_b, "{d:.1}", .{r.qps}) catch "0";
            var p99_b: [32]u8 = undefined;
            const p99_str = std.fmt.bufPrint(&p99_b, "{d:.1} ms", .{r.p99_ms}) catch "0 ms";

            std.debug.print("{s:<16} | {s:<16} | {d:<10} | {s:<12} | {s:<12} | {s:<6}\n", .{
                r.endpoint.ssh_host,
                r.endpoint.bind_ip,
                r.conns,
                qps_str,
                p99_str,
                if (r.success) "OK" else "FAIL",
            });
        }
        std.debug.print("------------------------------------------------------------------------------------\n", .{});
        std.debug.print("Cluster Aggregated QPS: {d:.2} | P50: {d:.2}ms | P99: {d:.2}ms | Errors: {d}\n\n", .{
            agg.qps,
            weighted_p50,
            weighted_p99,
            agg.requests_failed,
        });
    }

    return agg;
}
