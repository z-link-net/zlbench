const std = @import("std");
pub const cli = @import("../cli.zig");
pub const config_mod = @import("../config/config.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
pub const time = @import("../stats/time.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const cluster = @import("../orchestrator/cluster.zig");
const address = @import("../proto/address.zig");

const c = @cImport({
    @cInclude("sys/types.h");
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("netinet/tcp.h");
    @cInclude("arpa/inet.h");
    @cInclude("sys/epoll.h");
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("errno.h");
});

const csys = @import("../engine/csys.zig");
const ssl_c = csys.c;

pub const CapacityResult = struct {
    scenario: u8, // 'A', 'B', 'C'
    scenario_name: []const u8,
    target_conns: usize,
    established_conns: usize,
    dropped_conns: usize,
    connect_rate: f64 = 0.0,
    p50_ms: f64 = 0.0,
    p90_ms: f64 = 0.0,
    p99_ms: f64 = 0.0,
    max_ms: f64 = 0.0,
    heartbeats_sent: u64 = 0,
    heartbeats_success: u64 = 0,
    heartbeats_failed: u64 = 0,
    qps: f64 = 0.0,
    success: bool = false,
    sla_verdict: []const u8 = "FAIL",
};

const ConnState = struct {
    fd: c_int,
    connected: bool = false,
    send_time_ns: u64 = 0,
    pending: bool = false,
    // P2-7: TLS 支持
    ssl: ?*ssl_c.SSL = null,
    tls_handshake_done: bool = false,
};

fn setNonBlocking(fd: c_int) !void {
    const flags = c.fcntl(fd, c.F_GETFL, @as(c_int, 0));
    if (flags < 0) return error.FcntlFailed;
    if (c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0) return error.FcntlFailed;
}

/// 执行单机连接容量评测
/// P2-7: 新增 is_tls 参数支持 TLS 连接容量测试
pub fn runLocalCapacity(
    allocator: std.mem.Allocator,
    target_url: cli.ParsedUrl,
    target_ip: []const u8,
    concurrency: usize,
    duration_s: f64,
    keepalive_interval_s: f64,
    bind_ip_opt: ?[]const u8,
    mode: u8, // 'A', 'B', 'C'
    is_tls: bool,
) !CapacityResult {
    var res = CapacityResult{
        .scenario = mode,
        .scenario_name = switch (mode) {
            'A' => "Scenario A (Idle Connections)",
            'B' => "Scenario B (Keep-Alive Heartbeat)",
            'C' => "Scenario C (Full Saturation)",
            else => "Scenario A",
        },
        .target_conns = concurrency,
        .established_conns = 0,
        .dropped_conns = 0,
        .success = false,
        .sla_verdict = "FAIL",
    };

    // P2-7: TLS SSL_CTX 初始化
    var ssl_ctx: ?*ssl_c.SSL_CTX = null;
    if (is_tls) {
        ssl_ctx = ssl_c.SSL_CTX_new(ssl_c.TLS_client_method());
        if (ssl_ctx == null) return error.SslInitFailed;
        ssl_c.SSL_CTX_set_verify(ssl_ctx.?, ssl_c.SSL_VERIFY_NONE, null);
    }
    defer {
        if (ssl_ctx) |ctx| ssl_c.SSL_CTX_free(ctx);
    }

    const epfd = c.epoll_create1(0);
    if (epfd < 0) return error.EpollCreateFailed;
    defer _ = c.close(epfd);

    var conns = try allocator.alloc(ConnState, concurrency);
    defer allocator.free(conns);

    // 解析目标地址（双栈字面量解析，fail-closed：非 IP 字面量/非法地址显式报错）
    const tip = if (target_ip.len > 0) target_ip else target_url.host;
    const target_sa = address.parseIpLiteral(tip, target_url.port) orelse return error.InvalidAddress;

    // 解析源绑定地址
    // 源绑定地址：地址族必须与目标一致，否则跳过（不绑错族）
    var bind_sa: ?address.SockAddr = null;
    if (bind_ip_opt) |bip| {
        if (bip.len > 0) {
            if (address.parseBindLiteral(bip)) |b| {
                if (b.sa.ss_family == target_sa.sa.ss_family) bind_sa = b;
            }
        }
    }

    const start_connect_ns = time.nanoTimestamp();
    var established: usize = 0;

    // 批量非阻塞发起连接
    for (0..concurrency) |i| {
        const sock = c.socket(target_sa.sa.ss_family, c.SOCK_STREAM, 0);
        if (sock < 0) {
            conns[i] = .{ .fd = -1 };
            continue;
        }

        // TCP_NODELAY
        const one: c_int = 1;
        _ = c.setsockopt(sock, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));

        // 显式绑定源 IP
        if (bind_sa) |*bsa| {
            _ = c.bind(sock, @ptrCast(&bsa.sa), bsa.len);
        }

        setNonBlocking(sock) catch {
            _ = c.close(sock);
            conns[i] = .{ .fd = -1 };
            continue;
        };

        var ev = c.epoll_event{
            .events = c.EPOLLOUT | c.EPOLLIN | c.EPOLLRDHUP | c.EPOLLERR,
            .data = .{ .u64 = i },
        };
        _ = c.epoll_ctl(epfd, c.EPOLL_CTL_ADD, sock, &ev);

        const ret = c.connect(sock, @ptrCast(&target_sa.sa), target_sa.len);
        if (ret == 0) {
            conns[i] = .{ .fd = sock, .connected = true };
            established += 1;
            // P2-7: TLS 连接在 TCP 建连后需要额外握手
            if (is_tls and ssl_ctx != null) {
                const ssl_obj = ssl_c.SSL_new(ssl_ctx.?);
                if (ssl_obj != null) {
                    _ = ssl_c.SSL_set_fd(ssl_obj.?, sock);
                    _ = ssl_c.SSL_set_tlsext_host_name(ssl_obj.?, target_url.host.ptr);
                    conns[i].ssl = ssl_obj;
                    // 非阻塞 TLS 握手会在后续 epoll 循环中完成
                    conns[i].tls_handshake_done = false;
                }
            } else {
                conns[i].tls_handshake_done = true;
            }
        } else {
            conns[i] = .{ .fd = sock, .connected = false };
            // P2-7: 非阻塞连接中也需要预建 SSL 对象
            if (is_tls and ssl_ctx != null) {
                const ssl_obj = ssl_c.SSL_new(ssl_ctx.?);
                if (ssl_obj != null) {
                    _ = ssl_c.SSL_set_fd(ssl_obj.?, sock);
                    _ = ssl_c.SSL_set_tlsext_host_name(ssl_obj.?, target_url.host.ptr);
                    conns[i].ssl = ssl_obj;
                    conns[i].tls_handshake_done = false;
                }
            } else {
                conns[i].tls_handshake_done = true;
            }
        }
    }

    // 建立循环：等待所有连接就绪或超时（建连窗口最多 10 秒）
    const conn_deadline_ns = start_connect_ns + 10 * 1_000_000_000;
    var events: [1024]c.epoll_event = undefined;

    while (established < concurrency and time.nanoTimestamp() < conn_deadline_ns) {
        const n = c.epoll_wait(epfd, &events, 1024, 50);
        if (n <= 0) continue;

        for (0..@intCast(n)) |ev_idx| {
            const idx: usize = @intCast(events[ev_idx].data.u64);
            if (idx >= concurrency) continue;
            if (conns[idx].connected) continue;

            var sock_err: c_int = 0;
            var err_len: c.socklen_t = @sizeOf(c_int);
            if (c.getsockopt(conns[idx].fd, c.SOL_SOCKET, c.SO_ERROR, &sock_err, &err_len) == 0 and sock_err == 0) {
                conns[idx].connected = true;
                established += 1;
                // P2-7: TLS 握手初始化
                if (is_tls and conns[idx].ssl != null) {
                    // 尝试非阻塞 TLS 握手
                    const r = ssl_c.SSL_connect(conns[idx].ssl.?);
                    if (r == 1) {
                        conns[idx].tls_handshake_done = true;
                    }
                    // r < 0 时需后续 epoll 驱动重试
                }
                // 建连成功后切换为监听输入与远端挂断
                var ev = c.epoll_event{
                    .events = c.EPOLLIN | c.EPOLLRDHUP | c.EPOLLERR,
                    .data = .{ .u64 = idx },
                };
                _ = c.epoll_ctl(epfd, c.EPOLL_CTL_MOD, conns[idx].fd, &ev);
            }
        }
    }

    const conn_elapsed_s = @as(f64, @floatFromInt(time.nanoTimestamp() - start_connect_ns)) / 1_000_000_000.0;
    res.established_conns = established;
    res.connect_rate = if (conn_elapsed_s > 0) @as(f64, @floatFromInt(established)) / conn_elapsed_s else 0.0;

    // 持有 / 心跳阶段
    const hold_deadline_ns = time.nanoTimestamp() + @as(u64, @intFromFloat(duration_s * 1_000_000_000.0));
    var next_heartbeat_ns = time.nanoTimestamp();
    const interval_ns = @as(u64, @intFromFloat(keepalive_interval_s * 1_000_000_000.0));
    var lat = metrics.LatencyHistogram{};

    var req_buf: [256]u8 = undefined;
    const http_req = std.fmt.bufPrint(
        &req_buf,
        "GET / HTTP/1.1\r\nHost: {s}:{d}\r\nUser-Agent: zlbench-capacity\r\nConnection: keep-alive\r\n\r\n",
        .{ target_url.host, target_url.port },
    ) catch "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";

    var dropped: usize = 0;

    while (time.nanoTimestamp() < hold_deadline_ns) {
        // 如果是场景 B (Keep-Alive)，定时触发心跳
        const now = time.nanoTimestamp();
        if (mode == 'B' and now >= next_heartbeat_ns) {
            next_heartbeat_ns = now + interval_ns;
            for (0..concurrency) |i| {
                if (conns[i].connected and !conns[i].pending and conns[i].tls_handshake_done) {
                    conns[i].send_time_ns = now;
                    conns[i].pending = true;
                    res.heartbeats_sent += 1;
                    // P2-7: TLS 连接用 SSL_write
                    if (conns[i].ssl) |s| {
                        _ = ssl_c.SSL_write(s, http_req.ptr, @intCast(http_req.len));
                    } else {
                        _ = c.send(conns[i].fd, http_req.ptr, http_req.len, 0);
                    }
                }
            }
        }

        const n = c.epoll_wait(epfd, &events, 1024, 50);
        if (n <= 0) continue;

        for (0..@intCast(n)) |ev_idx| {
            const ev = events[ev_idx];
            const idx: usize = @intCast(ev.data.u64);
            if (idx >= concurrency) continue;

            if ((ev.events & (c.EPOLLRDHUP | c.EPOLLERR | c.EPOLLHUP)) != 0) {
                // 远端断开连接
                if (conns[idx].connected) {
                    conns[idx].connected = false;
                    dropped += 1;
                    if (conns[idx].ssl) |s| ssl_c.SSL_free(s);
                    conns[idx].ssl = null;
                    _ = c.epoll_ctl(epfd, c.EPOLL_CTL_DEL, conns[idx].fd, null);
                    _ = c.close(conns[idx].fd);
                    conns[idx].fd = -1;
                }
                continue;
            }

            if ((ev.events & c.EPOLLIN) != 0) {
                var recv_buf: [2048]u8 = undefined;
                // P2-7: TLS 连接用 SSL_read
                const r = if (conns[idx].ssl) |s|
                    ssl_c.SSL_read(s, &recv_buf, @intCast(recv_buf.len))
                else
                    c.recv(conns[idx].fd, &recv_buf, recv_buf.len, 0);
                if (r > 0) {
                    if (mode == 'B' and conns[idx].pending) {
                        const elapsed_ns = time.nanoTimestamp() - conns[idx].send_time_ns;
                        lat.record(elapsed_ns);
                        conns[idx].pending = false;
                        res.heartbeats_success += 1;
                    }
                } else if (r == 0) {
                    // EOF
                    if (conns[idx].connected) {
                        conns[idx].connected = false;
                        dropped += 1;
                        if (conns[idx].ssl) |s| ssl_c.SSL_free(s);
                        conns[idx].ssl = null;
                        _ = c.epoll_ctl(epfd, c.EPOLL_CTL_DEL, conns[idx].fd, null);
                        _ = c.close(conns[idx].fd);
                        conns[idx].fd = -1;
                    }
                }
            }
        }
    }

    res.dropped_conns = dropped;

    // 清理所有 socket 句柄
    for (0..concurrency) |i| {
        if (conns[i].ssl) |s| {
            _ = ssl_c.SSL_shutdown(s);
            ssl_c.SSL_free(s);
            conns[i].ssl = null;
        }
        if (conns[i].fd >= 0) {
            _ = c.close(conns[i].fd);
            conns[i].fd = -1;
        }
    }

    // 计算延迟分布与通过率
    if (lat.count > 0) {
        res.p50_ms = @as(f64, @floatFromInt(lat.percentile(50.0))) / 1_000_000.0;
        res.p90_ms = @as(f64, @floatFromInt(lat.percentile(90.0))) / 1_000_000.0;
        res.p99_ms = @as(f64, @floatFromInt(lat.percentile(99.0))) / 1_000_000.0;
        res.max_ms = @as(f64, @floatFromInt(lat.max_ns)) / 1_000_000.0;
        if (duration_s > 0) res.qps = @as(f64, @floatFromInt(res.heartbeats_success)) / duration_s;
    }

    // 门禁判定：场景 A: 建连成功率 >= 95%, 零提前断开；场景 B: P99 < 3000ms
    const est_pct = if (concurrency > 0) (@as(f64, @floatFromInt(established)) / @as(f64, @floatFromInt(concurrency))) * 100.0 else 0.0;
    if (mode == 'A') {
        res.success = (est_pct >= 95.0 and dropped == 0);
    } else if (mode == 'B') {
        res.success = (est_pct >= 95.0 and dropped == 0 and res.p99_ms <= 3000.0);
    } else {
        res.success = (est_pct >= 90.0);
    }

    res.sla_verdict = if (res.success) "PASS" else "FAIL";
    return res;
}

/// 打印 ASCII 连接容量报告矩阵
pub fn printCapacityReport(results: []const CapacityResult) void {
    std.debug.print("====================================================================================\n", .{});
    std.debug.print("ZLBench Connection Capacity Scalability Report (C10K -> C100K+)\n", .{});
    std.debug.print("====================================================================================\n", .{});
    std.debug.print("{s:<28} | {s:<10} | {s:<10} | {s:<10} | {s:<12} | {s:<6}\n", .{
        "Capacity Scenario",
        "Target",
        "Established",
        "Dropped",
        "P99 Latency",
        "SLA",
    });
    std.debug.print("------------------------------------------------------------------------------------\n", .{});

    var all_pass = true;
    for (results) |r| {
        if (!r.success) all_pass = false;
        var p99_b: [32]u8 = undefined;
        const p99_str = if (r.scenario == 'B')
            std.fmt.bufPrint(&p99_b, "{d:.1} ms", .{r.p99_ms}) catch "-"
        else
            "-";

        std.debug.print("{s:<28} | {d:<10} | {d:<10} | {d:<10} | {s:<12} | {s:<6}\n", .{
            r.scenario_name,
            r.target_conns,
            r.established_conns,
            r.dropped_conns,
            p99_str,
            r.sla_verdict,
        });
    }

    std.debug.print("====================================================================================\n", .{});
    std.debug.print("Overall Capacity Evaluation Verdict: {s}\n\n", .{if (all_pass) "PASS" else "FAIL"});
}

/// 输出 JSON 格式报告
pub fn printCapacityJson(results: []const CapacityResult) !void {
    metrics.printStdout("{{\n  \"scenarios\": [\n", .{});
    for (results, 0..) |r, idx| {
        metrics.printStdout("    {{\n", .{});
        metrics.printStdout("      \"scenario\": \"{s}\",\n", .{r.scenario_name});
        metrics.printStdout("      \"target_connections\": {d},\n", .{r.target_conns});
        metrics.printStdout("      \"established_connections\": {d},\n", .{r.established_conns});
        metrics.printStdout("      \"dropped_connections\": {d},\n", .{r.dropped_conns});
        metrics.printStdout("      \"connect_rate\": {d:.2},\n", .{r.connect_rate});
        metrics.printStdout("      \"p99_ms\": {d:.2},\n", .{r.p99_ms});
        metrics.printStdout("      \"qps\": {d:.2},\n", .{r.qps});
        metrics.printStdout("      \"success\": {s},\n", .{if (r.success) "true" else "false"});
        metrics.printStdout("      \"sla\": \"{s}\"\n", .{r.sla_verdict});
        metrics.printStdout("    }}{s}\n", .{if (idx + 1 < results.len) "," else ""});
    }
    metrics.printStdout("  ]\n}}\n", .{});
}

/// 分布式容量压测 Worker 上下文
const DistCapacityCtx = struct {
    allocator: std.mem.Allocator,
    zl_cfg: ZlbenchConfig,
    endpoint: config_mod.Endpoint,
    assigned_conns: usize,
    duration_s: f64,
    mode: u8,
    interval_s: f64,
    url: []const u8,
    result: CapacityResult,

    pub fn run(self: *DistCapacityCtx) void {
        self.result = CapacityResult{
            .scenario = self.mode,
            .scenario_name = "Distributed",
            .target_conns = self.assigned_conns,
            .established_conns = 0,
            .dropped_conns = 0,
            .success = false,
        };

        var cmd_b: [512]u8 = undefined;
        const mode_char: [1]u8 = .{self.mode};
        const remote_cmd = std.fmt.bufPrint(
            &cmd_b,
            "{s} capacity -s {s} -c {d} -d {d:.1}s --interval {d:.1}s -b {s} --json '{s}'",
            .{
                self.zl_cfg.cluster.remote_bin,
                &mode_char,
                self.assigned_conns,
                self.duration_s,
                self.interval_s,
                self.endpoint.bind_ip,
                self.url,
            },
        ) catch return;

        const res = cluster.execSsh(self.allocator, self.zl_cfg.cluster.bind_ip, self.endpoint.ssh_host, remote_cmd) catch return;
        defer self.allocator.free(res.stdout);
        defer self.allocator.free(res.stderr);

        const raw_output = if (std.mem.indexOfScalar(u8, res.stdout, '{') != null) res.stdout else res.stderr;
        const json_start = std.mem.indexOfScalar(u8, raw_output, '{') orelse return;
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw_output[json_start..], .{}) catch return;
        defer parsed.deinit();

        const root = parsed.value;
        if (root != .object) return;
        const scens = root.object.get("scenarios") orelse return;
        if (scens != .array or scens.array.items.len == 0) return;
        const first = scens.array.items[0];
        if (first != .object) return;

        if (first.object.get("established_connections")) |v| {
            if (v == .integer) self.result.established_conns = @intCast(v.integer);
        }
        if (first.object.get("dropped_connections")) |v| {
            if (v == .integer) self.result.dropped_conns = @intCast(v.integer);
        }
        if (first.object.get("p99_ms")) |v| {
            if (v == .float) self.result.p99_ms = v.float;
            if (v == .integer) self.result.p99_ms = @as(f64, @floatFromInt(v.integer));
        }
        if (first.object.get("connect_rate")) |v| {
            if (v == .float) self.result.connect_rate = v.float;
            if (v == .integer) self.result.connect_rate = @as(f64, @floatFromInt(v.integer));
        }
        if (first.object.get("success")) |v| {
            if (v == .bool) self.result.success = v.bool;
        }
    }
};

/// 跨集群多节点分布式容量压测
pub fn runDistributedCapacity(
    allocator: std.mem.Allocator,
    zl_cfg: ZlbenchConfig,
    base_cli_cfg: cli.Config,
    mode: u8,
) !CapacityResult {
    const endpoints = try zl_cfg.cluster.getEndpointsFiltered(allocator, base_cli_cfg.selected_nodes);
    defer allocator.free(endpoints);

    if (endpoints.len == 0) return error.NoEndpoints;

    std.debug.print(">>> [Distributed Capacity] Dispatching to {d} Source IP Endpoints <<<\n", .{endpoints.len});

    const conns_per_ep = base_cli_cfg.connections / endpoints.len;
    var remainder = base_cli_cfg.connections % endpoints.len;

    var contexts = try allocator.alloc(DistCapacityCtx, endpoints.len);
    defer allocator.free(contexts);
    var threads = try allocator.alloc(std.Thread, endpoints.len);
    defer allocator.free(threads);

    for (endpoints, 0..) |ep, idx| {
        const assigned = conns_per_ep + if (remainder > 0) @as(usize, 1) else @as(usize, 0);
        if (remainder > 0) remainder -= 1;

        contexts[idx] = DistCapacityCtx{
            .allocator = allocator,
            .zl_cfg = zl_cfg,
            .endpoint = ep,
            .assigned_conns = assigned,
            .duration_s = base_cli_cfg.duration_s,
            .mode = mode,
            .interval_s = base_cli_cfg.interval_s orelse 5.0,
            .url = base_cli_cfg.raw_url,
            .result = undefined,
        };
        threads[idx] = try std.Thread.spawn(.{}, DistCapacityCtx.run, .{&contexts[idx]});
    }

    for (threads) |t| t.join();

    var agg = CapacityResult{
        .scenario = mode,
        .scenario_name = switch (mode) {
            'A' => "Scenario A (Idle Connections)",
            'B' => "Scenario B (Keep-Alive Heartbeat)",
            'C' => "Scenario C (Full Saturation)",
            else => "Scenario A",
        },
        .target_conns = base_cli_cfg.connections,
        .established_conns = 0,
        .dropped_conns = 0,
        .success = true,
        .sla_verdict = "PASS",
    };

    var max_p99: f64 = 0.0;
    for (contexts) |ctx| {
        const r = ctx.result;
        agg.established_conns += r.established_conns;
        agg.dropped_conns += r.dropped_conns;
        agg.connect_rate += r.connect_rate;
        if (r.p99_ms > max_p99) max_p99 = r.p99_ms;
        if (!r.success) agg.success = false;
    }
    agg.p99_ms = max_p99;
    agg.sla_verdict = if (agg.success) "PASS" else "FAIL";

    return agg;
}
