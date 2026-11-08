const std = @import("std");
pub const cli = @import("../cli.zig");
pub const config_mod = @import("../config/config.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
pub const time = @import("../stats/time.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const cluster = @import("../orchestrator/cluster.zig");
const remote_exec = @import("../orchestrator/remote_exec.zig");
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

/// 建连失败 errno 归因槽位：容量测试最常见的四类根因 + 连接被拒 + 超时
pub const ERRNO_SLOTS = 6;
const ERRNO_CODES = [_]c_int{
    c.EADDRNOTAVAIL, // 源 IP / 端口耗尽（TIME_WAIT 堆积、ephemeral 端口用尽）
    c.EMFILE, // 本进程 fd 上限
    c.ENFILE, // 系统 fd 上限
    c.EADDRINUSE,
    c.ECONNREFUSED, // accept 队列已满 / 服务未监听
    c.ETIMEDOUT,
};
const ERRNO_NAMES = [_][]const u8{ "EADDRNOTAVAIL", "EMFILE", "ENFILE", "EADDRINUSE", "ECONNREFUSED", "ETIMEDOUT" };

pub const CapacityResult = struct {
    scenario: u8, // 'A', 'B', 'C'
    scenario_name: []const u8,
    target_conns: usize,
    established_conns: usize,
    dropped_conns: usize,
    connect_rate: f64 = 0.0,
    /// connect()/bind() 直接失败，或被 SO_ERROR 判死的连接数
    connect_failures: u64 = 0,
    /// 10s 建连窗口内仍未完成的连接数（按建连超时归因）
    connect_pending_timeout: u64 = 0,
    errno_counts: [ERRNO_SLOTS]u64 = [_]u64{0} ** ERRNO_SLOTS,
    errno_other: u64 = 0,
    /// 场景 C 的重连成功次数
    reconnects: u64 = 0,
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

const ConnectAttempt = struct {
    /// <0 表示失败
    fd: c_int,
    err: c_int,
    in_progress: bool,
};

fn setNonBlocking(fd: c_int) !void {
    const flags = c.fcntl(fd, c.F_GETFL, @as(c_int, 0));
    if (flags < 0) return error.FcntlFailed;
    if (c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0) return error.FcntlFailed;
}

fn noteErrno(res: *CapacityResult, code: c_int) void {
    for (ERRNO_CODES, 0..) |known, i| {
        if (code == known) {
            res.errno_counts[i] += 1;
            return;
        }
    }
    res.errno_other += 1;
}

/// 把 errno 计数渲染成一行摘要（无失败时返回空串）
fn errnoSummary(res: *const CapacityResult, buf: []u8) []const u8 {
    var n: usize = 0;
    for (ERRNO_CODES, 0..) |_, i| {
        if (res.errno_counts[i] == 0) continue;
        const w = std.fmt.bufPrint(buf[n..], "{s}{s}={d}", .{
            if (n == 0) "" else " ",
            ERRNO_NAMES[i],
            res.errno_counts[i],
        }) catch return buf[0..n];
        n += w.len;
    }
    if (res.errno_other > 0) {
        const w = std.fmt.bufPrint(buf[n..], "{s}other={d}", .{ if (n == 0) "" else " ", res.errno_other }) catch return buf[0..n];
        n += w.len;
    }
    return buf[0..n];
}

fn closeSlot(epfd: c_int, conn: *ConnState) void {
    if (conn.fd >= 0) {
        _ = c.epoll_ctl(epfd, c.EPOLL_CTL_DEL, conn.fd, null);
        _ = c.close(conn.fd);
        conn.fd = -1;
    }
    if (conn.ssl) |s| ssl_c.SSL_free(s);
    conn.ssl = null;
    conn.connected = false;
    conn.pending = false;
    conn.tls_handshake_done = false;
}

/// 发起非阻塞连接：注册 EPOLLOUT，区分"进行中"与"硬失败"。
/// 硬失败必须立刻返回 errno，不能当成 pending 挂到截止时间。
fn beginConnect(
    epfd: c_int,
    target_sa: *const address.SockAddr,
    bind_sa: ?*const address.SockAddr,
    slot: usize,
) ConnectAttempt {
    const sock = c.socket(target_sa.sa.ss_family, c.SOCK_STREAM, 0);
    if (sock < 0) return .{ .fd = -1, .err = std.c._errno().*, .in_progress = false };

    const one: c_int = 1;
    _ = c.setsockopt(sock, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));

    // 源地址绑定失败必须显式失败：静默忽略会让"多源 IP 打流"结果完全失真
    if (bind_sa) |bsa| {
        if (c.bind(sock, @ptrCast(&bsa.sa), bsa.len) != 0) {
            const e = std.c._errno().*;
            _ = c.close(sock);
            return .{ .fd = -1, .err = e, .in_progress = false };
        }
    }

    setNonBlocking(sock) catch {
        _ = c.close(sock);
        return .{ .fd = -1, .err = 0, .in_progress = false };
    };

    var ev = c.epoll_event{
        .events = c.EPOLLOUT | c.EPOLLIN | c.EPOLLRDHUP | c.EPOLLERR,
        .data = .{ .u64 = slot },
    };
    _ = c.epoll_ctl(epfd, c.EPOLL_CTL_ADD, sock, &ev);

    const ret = c.connect(sock, @ptrCast(&target_sa.sa), target_sa.len);
    if (ret == 0) return .{ .fd = sock, .err = 0, .in_progress = false };

    const e = std.c._errno().*;
    if (e == c.EINPROGRESS or e == c.EALREADY or e == c.EINTR) {
        return .{ .fd = sock, .err = 0, .in_progress = true };
    }

    _ = c.epoll_ctl(epfd, c.EPOLL_CTL_DEL, sock, null);
    _ = c.close(sock);
    return .{ .fd = -1, .err = e, .in_progress = false };
}

fn attachTls(conn: *ConnState, ssl_ctx: ?*ssl_c.SSL_CTX, host: []const u8) void {
    if (ssl_ctx) |ctx| {
        const ssl_obj = ssl_c.SSL_new(ctx);
        if (ssl_obj != null) {
            _ = ssl_c.SSL_set_fd(ssl_obj.?, conn.fd);
            var host_buf: [256]u8 = undefined;
            if (host.len > 0 and host.len < host_buf.len) {
                @memcpy(host_buf[0..host.len], host);
                host_buf[host.len] = 0;
                _ = ssl_c.SSL_set_tlsext_host_name(ssl_obj.?, host_buf[0..host.len :0].ptr);
            }
            conn.ssl = ssl_obj;
            conn.tls_handshake_done = false;
            return;
        }
    }
    conn.tls_handshake_done = true;
}

/// 连接就绪后补 TLS 握手（非阻塞，未完成会在后续 epoll 中继续推进）
fn finishConnect(conn: *ConnState, is_tls: bool, ssl_ctx: ?*ssl_c.SSL_CTX, host: []const u8) void {
    if (!is_tls) {
        conn.tls_handshake_done = true;
        return;
    }
    attachTls(conn, ssl_ctx, host);
    if (conn.ssl) |s| {
        if (ssl_c.SSL_connect(s) == 1) conn.tls_handshake_done = true;
    }
}

fn watchReadable(epfd: c_int, conn: *ConnState, slot: usize) void {
    if (conn.fd < 0) return;
    var ev = c.epoll_event{
        .events = c.EPOLLIN | c.EPOLLRDHUP | c.EPOLLERR,
        .data = .{ .u64 = slot },
    };
    _ = c.epoll_ctl(epfd, c.EPOLL_CTL_MOD, conn.fd, &ev);
}

/// 场景 C 的"断开即重连"。失败会计入 errno 归因，等下一次 tick 再试。
fn startReconnect(
    epfd: c_int,
    target_sa: *const address.SockAddr,
    bind_ptr: ?*const address.SockAddr,
    slot: usize,
    conn: *ConnState,
    is_tls: bool,
    ssl_ctx: ?*ssl_c.SSL_CTX,
    host: []const u8,
    res: *CapacityResult,
) void {
    const attempt = beginConnect(epfd, target_sa, bind_ptr, slot);
    if (attempt.fd < 0) {
        res.connect_failures += 1;
        noteErrno(res, attempt.err);
        return;
    }
    conn.fd = attempt.fd;
    if (attempt.in_progress) {
        if (is_tls) attachTls(conn, ssl_ctx, host) else conn.tls_handshake_done = true;
        return;
    }
    conn.connected = true;
    res.reconnects += 1;
    finishConnect(conn, is_tls, ssl_ctx, host);
    watchReadable(epfd, conn, slot);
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
    verify_tls: bool,
) !CapacityResult {
    if (concurrency == 0) return error.InvalidConcurrency;

    var res = CapacityResult{
        .scenario = mode,
        .scenario_name = switch (mode) {
            'A' => "Scenario A (Idle Connections)",
            'B' => "Scenario B (Keep-Alive Heartbeat)",
            'C' => "Scenario C (Full Saturation Churn)",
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
        // --verify-tls 时做链校验 + 系统根证书 + 主机名匹配，与其它引擎口径一致；
        // 否则默认不校验（压测常针对自签名测试端点）。
        if (verify_tls) {
            _ = ssl_c.SSL_CTX_set_verify(ssl_ctx.?, ssl_c.SSL_VERIFY_PEER, null);
            _ = ssl_c.SSL_CTX_set_default_verify_paths(ssl_ctx.?);
            if (ssl_c.SSL_CTX_get0_param(ssl_ctx.?)) |param| {
                _ = ssl_c.X509_VERIFY_PARAM_set1_host(param, target_url.host.ptr, target_url.host.len);
            }
        } else {
            ssl_c.SSL_CTX_set_verify(ssl_ctx.?, ssl_c.SSL_VERIFY_NONE, null);
        }
    }
    defer {
        if (ssl_ctx) |ctx| ssl_c.SSL_CTX_free(ctx);
    }

    const epfd = c.epoll_create1(0);
    if (epfd < 0) return error.EpollCreateFailed;
    defer _ = c.close(epfd);

    var conns = try allocator.alloc(ConnState, concurrency);
    defer allocator.free(conns);
    for (conns) |*cs| cs.* = .{ .fd = -1 };

    // 解析目标地址（双栈字面量解析，fail-closed：非 IP 字面量/非法地址显式报错）
    const tip = if (target_ip.len > 0) target_ip else target_url.host;
    const target_sa = address.parseIpLiteral(tip, target_url.port) orelse return error.InvalidAddress;

    // 源绑定地址：地址族必须与目标一致，否则跳过（不绑错族）
    var bind_sa: ?address.SockAddr = null;
    if (bind_ip_opt) |bip| {
        if (bip.len > 0) {
            if (address.parseBindLiteral(bip)) |b| {
                if (b.sa.ss_family == target_sa.sa.ss_family) bind_sa = b;
            }
        }
    }
    const bind_ptr: ?*const address.SockAddr = if (bind_sa != null) &bind_sa.? else null;

    const start_connect_ns = time.nanoTimestamp();
    var established: usize = 0;

    // 批量非阻塞发起连接
    for (0..concurrency) |i| {
        const attempt = beginConnect(epfd, &target_sa, bind_ptr, i);
        if (attempt.fd < 0) {
            res.connect_failures += 1;
            noteErrno(&res, attempt.err);
            continue;
        }
        conns[i].fd = attempt.fd;
        if (attempt.in_progress) {
            if (is_tls) attachTls(&conns[i], ssl_ctx, target_url.host) else conns[i].tls_handshake_done = true;
            continue;
        }
        conns[i].connected = true;
        established += 1;
        finishConnect(&conns[i], is_tls, ssl_ctx, target_url.host);
        watchReadable(epfd, &conns[i], i);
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
            if (conns[idx].connected or conns[idx].fd < 0) continue;

            var sock_err: c_int = 0;
            var err_len: c.socklen_t = @sizeOf(c_int);
            if (c.getsockopt(conns[idx].fd, c.SOL_SOCKET, c.SO_ERROR, &sock_err, &err_len) != 0) continue;

            if (sock_err != 0) {
                // 建连被否：记录根因并释放槽位，不再挂到截止时间
                res.connect_failures += 1;
                noteErrno(&res, sock_err);
                closeSlot(epfd, &conns[idx]);
                continue;
            }

            conns[idx].connected = true;
            established += 1;
            finishConnect(&conns[idx], is_tls, ssl_ctx, target_url.host);
            watchReadable(epfd, &conns[idx], idx);
        }
    }

    // 10s 窗口内仍未完成的连接：显式关闭 + 归因为建连超时
    for (conns) |*cs| {
        if (cs.fd >= 0 and !cs.connected) {
            res.connect_pending_timeout += 1;
            closeSlot(epfd, cs);
        }
    }

    const conn_elapsed_s = @as(f64, @floatFromInt(time.nanoTimestamp() - start_connect_ns)) / 1_000_000_000.0;
    res.established_conns = established;
    res.connect_rate = if (conn_elapsed_s > 0) @as(f64, @floatFromInt(established)) / conn_elapsed_s else 0.0;

    // 持有 / 心跳 / churn 阶段
    const duration_ns: u64 = @intFromFloat(@max(duration_s, 0.0) * 1_000_000_000.0);
    const hold_deadline_ns = time.nanoTimestamp() + duration_ns;
    var next_heartbeat_ns = time.nanoTimestamp();
    const interval_ns: u64 = @intFromFloat(@max(keepalive_interval_s, 0.1) * 1_000_000_000.0);
    var lat = metrics.LatencyHistogram{};

    var req_buf: [256]u8 = undefined;
    const http_req = std.fmt.bufPrint(
        &req_buf,
        "GET / HTTP/1.1\r\nHost: {s}:{d}\r\nUser-Agent: zlbench-capacity\r\nConnection: keep-alive\r\n\r\n",
        .{ target_url.host, target_url.port },
    ) catch "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";

    var dropped: usize = 0;

    while (time.nanoTimestamp() < hold_deadline_ns) {
        const now = time.nanoTimestamp();

        // 场景 B：周期心跳；场景 C：只要连接空闲就立刻发请求（饱和 churn），
        // 不等待心跳周期，否则 churn 速率会被 interval 人为限死。
        const fire = if (mode == 'C') true else (mode == 'B' and now >= next_heartbeat_ns);
        if (mode == 'B' and now >= next_heartbeat_ns) next_heartbeat_ns = now + interval_ns;
        if (fire) {
            for (0..concurrency) |i| {
                if (!conns[i].connected or conns[i].pending or !conns[i].tls_handshake_done) continue;
                conns[i].send_time_ns = now;
                conns[i].pending = true;
                res.heartbeats_sent += 1;
                const sent: isize = if (conns[i].ssl) |s|
                    ssl_c.SSL_write(s, http_req.ptr, @intCast(http_req.len))
                else
                    c.send(conns[i].fd, http_req.ptr, http_req.len, c.MSG_NOSIGNAL);
                if (sent <= 0) {
                    conns[i].pending = false;
                    res.heartbeats_failed += 1;
                }
            }
        }

        const n = c.epoll_wait(epfd, &events, 1024, 20);
        if (n <= 0) continue;

        for (0..@intCast(n)) |ev_idx| {
            const ev = events[ev_idx];
            const idx: usize = @intCast(ev.data.u64);
            if (idx >= concurrency) continue;
            if (conns[idx].fd < 0) continue;

            // 场景 C 的重连完成路径
            if (!conns[idx].connected) {
                var sock_err: c_int = 0;
                var err_len: c.socklen_t = @sizeOf(c_int);
                if (c.getsockopt(conns[idx].fd, c.SOL_SOCKET, c.SO_ERROR, &sock_err, &err_len) != 0) continue;
                if (sock_err != 0) {
                    noteErrno(&res, sock_err);
                    closeSlot(epfd, &conns[idx]);
                    continue;
                }
                conns[idx].connected = true;
                res.reconnects += 1;
                finishConnect(&conns[idx], is_tls, ssl_ctx, target_url.host);
                watchReadable(epfd, &conns[idx], idx);
                continue;
            }

            if ((ev.events & (c.EPOLLRDHUP | c.EPOLLERR | c.EPOLLHUP)) != 0) {
                // 远端断开连接
                dropped += 1;
                if (conns[idx].pending) {
                    conns[idx].pending = false;
                    res.heartbeats_failed += 1;
                }
                closeSlot(epfd, &conns[idx]);
                if (mode == 'C') {
                    startReconnect(epfd, &target_sa, bind_ptr, idx, &conns[idx], is_tls, ssl_ctx, target_url.host, &res);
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
                    if (conns[idx].pending) {
                        const elapsed_ns = time.nanoTimestamp() - conns[idx].send_time_ns;
                        lat.record(elapsed_ns);
                        conns[idx].pending = false;
                        res.heartbeats_success += 1;
                    }
                    if (mode == 'C') {
                        // 完成一次「建连 → 请求 → 响应 → 断开」，立即发起下一次建连
                        closeSlot(epfd, &conns[idx]);
                        startReconnect(epfd, &target_sa, bind_ptr, idx, &conns[idx], is_tls, ssl_ctx, target_url.host, &res);
                    }
                } else if (r == 0) {
                    // EOF
                    dropped += 1;
                    if (conns[idx].pending) {
                        conns[idx].pending = false;
                        res.heartbeats_failed += 1;
                    }
                    closeSlot(epfd, &conns[idx]);
                    if (mode == 'C') {
                        startReconnect(epfd, &target_sa, bind_ptr, idx, &conns[idx], is_tls, ssl_ctx, target_url.host, &res);
                    }
                }
            }
        }
    }

    res.dropped_conns = dropped;

    // 清理所有 socket 句柄
    for (conns) |*cs| {
        if (cs.ssl) |s| _ = ssl_c.SSL_shutdown(s);
        closeSlot(epfd, cs);
    }

    // 计算延迟分布与通过率
    if (lat.count > 0) {
        res.p50_ms = @as(f64, @floatFromInt(lat.percentile(50.0))) / 1_000_000.0;
        res.p90_ms = @as(f64, @floatFromInt(lat.percentile(90.0))) / 1_000_000.0;
        res.p99_ms = @as(f64, @floatFromInt(lat.percentile(99.0))) / 1_000_000.0;
        res.max_ms = @as(f64, @floatFromInt(lat.max_ns)) / 1_000_000.0;
    }
    if (duration_s > 0) res.qps = @as(f64, @floatFromInt(res.heartbeats_success)) / duration_s;

    // 门禁判定
    const est_pct = if (concurrency > 0) (@as(f64, @floatFromInt(established)) / @as(f64, @floatFromInt(concurrency))) * 100.0 else 0.0;
    switch (mode) {
        'A' => {
            // 静置档：建连成功率 >= 95% 且零提前断开
            res.success = (est_pct >= 95.0 and dropped == 0);
        },
        'B' => {
            // 心跳档：建连成功率 >= 95%、零断开、P99 <= 3000ms
            res.success = (est_pct >= 95.0 and dropped == 0 and res.p99_ms <= 3000.0);
        },
        'C' => {
            // 饱和 churn 档：建连 >= 90%、请求成功率 >= 99%、零建连硬失败
            const ok_pct = if (res.heartbeats_sent > 0)
                (@as(f64, @floatFromInt(res.heartbeats_success)) * 100.0) / @as(f64, @floatFromInt(res.heartbeats_sent))
            else
                0.0;
            res.success = (est_pct >= 90.0 and ok_pct >= 99.0 and res.connect_failures == 0);
        },
        else => {
            res.success = (est_pct >= 90.0);
        },
    }

    res.sla_verdict = if (res.success) "PASS" else "FAIL";
    return res;
}

/// 打印 ASCII 连接容量报告矩阵
pub fn printCapacityReport(results: []const CapacityResult) void {
    std.debug.print("====================================================================================\n", .{});
    std.debug.print("ZLBench Connection Capacity Scalability Report (C10K -> C100K+)\n", .{});
    std.debug.print("====================================================================================\n", .{});
    std.debug.print("{s:<30} | {s:<10} | {s:<10} | {s:<8} | {s:<10} | {s:<12} | {s:<6}\n", .{
        "Capacity Scenario",
        "Target",
        "Established",
        "Dropped",
        "ConnFail",
        "P99 Latency",
        "SLA",
    });
    std.debug.print("------------------------------------------------------------------------------------\n", .{});

    var all_pass = true;
    for (results) |r| {
        if (!r.success) all_pass = false;
        var p99_b: [48]u8 = undefined;
        const p99_str = if (r.scenario == 'B' or r.scenario == 'C')
            std.fmt.bufPrint(&p99_b, "{d:.1} ms", .{r.p99_ms}) catch "-"
        else
            "-";

        std.debug.print("{s:<30} | {d:<10} | {d:<10} | {d:<8} | {d:<10} | {s:<12} | {s:<6}\n", .{
            r.scenario_name,
            r.target_conns,
            r.established_conns,
            r.dropped_conns,
            r.connect_failures,
            p99_str,
            r.sla_verdict,
        });
    }

    // 有建连失败时把 errno 归因打出来：端口耗尽 / fd 上限 / accept 队列满的处置完全不同
    var printed_errno_header = false;
    for (results) |r| {
        if (r.connect_failures == 0 and r.connect_pending_timeout == 0 and r.errno_other == 0) continue;
        if (!printed_errno_header) {
            std.debug.print("------------------------------------------------------------------------------------\n", .{});
            std.debug.print("Connect failure attribution (errno):\n", .{});
            printed_errno_header = true;
        }
        var buf: [192]u8 = undefined;
        const summary = errnoSummary(&r, &buf);
        std.debug.print("  {s:<30} failures={d} pending_timeout={d} {s}{s}\n", .{
            r.scenario_name,
            r.connect_failures,
            r.connect_pending_timeout,
            if (summary.len > 0) "errno: " else "(no errno captured)",
            summary,
        });
    }

    std.debug.print("====================================================================================\n", .{});
    std.debug.print("Overall Capacity Evaluation Verdict: {s}\n\n", .{if (all_pass) "PASS" else "FAIL"});
}

/// 输出 JSON 格式报告
pub fn printCapacityJson(results: []const CapacityResult) !void {
    metrics.printStdout("{{\n  \"scenarios\": [\n", .{});
    for (results, 0..) |r, idx| {
        var errno_buf: [192]u8 = undefined;
        const errno_str = errnoSummary(&r, &errno_buf);
        metrics.printStdout("    {{\n      \"scenario\": \"{s}\",\n      \"target_connections\": {d},\n      \"established_connections\": {d},\n      \"dropped_connections\": {d},\n      \"connect_failures\": {d},\n      \"connect_pending_timeout\": {d},\n      \"connect_errno\": \"{s}\",\n      \"reconnects\": {d},\n      \"connect_rate\": {d:.2},\n      \"p50_ms\": {d:.2},\n      \"p90_ms\": {d:.2},\n      \"p99_ms\": {d:.2},\n      \"max_ms\": {d:.2},\n      \"heartbeats_sent\": {d},\n      \"heartbeats_success\": {d},\n      \"heartbeats_failed\": {d},\n      \"qps\": {d:.2},\n      \"success\": {s},\n      \"sla\": \"{s}\"\n    }}{s}\n", .{
            r.scenario_name,
            r.target_conns,
            r.established_conns,
            r.dropped_conns,
            r.connect_failures,
            r.connect_pending_timeout,
            errno_str,
            r.reconnects,
            r.connect_rate,
            r.p50_ms,
            r.p90_ms,
            r.p99_ms,
            r.max_ms,
            r.heartbeats_sent,
            r.heartbeats_success,
            r.heartbeats_failed,
            r.qps,
            if (r.success) "true" else "false",
            r.sla_verdict,
            if (idx + 1 < results.len) "," else "",
        });
    }
    metrics.printStdout("  ]\n}}\n", .{});
}

/// capacity 远端分发命令参数
pub const CapacityRemoteParams = struct {
    remote_bin: []const u8,
    /// 单字符场景名 "A"/"B"/"C"
    mode: []const u8,
    conns: usize,
    duration_s: f64,
    interval_s: f64,
    bind_ip: []const u8,
    url: []const u8,
    timeout_s: u64,
};

/// 组装远端 capacity 分发命令。参数登记与引号渲染与 run 分发共用 remote_exec
/// （评审 P2-13 收口）：本函数不再自己拼引号，也就不会再次出现"某个参数漏转义"。
/// URL 走同款 fail-closed 白名单——旧实现把 URL 原样嵌进 '{s}'，一个单引号即可逃逸
/// 引号在发压机上以 root 执行任意命令（2026-10-26 评审 P0-1）。
pub fn buildRemoteCapacityCommand(allocator: std.mem.Allocator, p: CapacityRemoteParams) ![]u8 {
    if (!remote_exec.isSafeUrlForShell(p.url)) return error.UnsafeUrl;
    var argv = remote_exec.Argv.init(allocator);
    defer argv.deinit();
    try argv.add("-s");
    try argv.add(p.mode);
    try argv.add("-c");
    try argv.addFmt("{d}", .{p.conns});
    try argv.add("-d");
    try argv.addFmt("{d:.1}s", .{p.duration_s});
    try argv.add("--interval");
    try argv.addFmt("{d:.1}s", .{p.interval_s});
    if (p.bind_ip.len > 0) {
        try argv.add("-b");
        try argv.add(p.bind_ip);
    }
    try argv.add("--json");
    try argv.add(p.url);
    return remote_exec.renderCommand(allocator, .{
        .timeout_s = p.timeout_s,
        .remote_bin = p.remote_bin,
        .subcmd = "capacity",
    }, &argv);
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

        // fail-closed 白名单：URL 含 shell 元字符直接拒绝分发（与 run 分路径同款口径）
        if (!cluster.isSafeUrlForShell(self.url)) {
            std.debug.print("  [!] {s}: unsafe url rejected (shell metachar)\n", .{self.endpoint.ssh_host});
            return;
        }
        const mode_char = [1]u8{self.mode};
        // 外层 timeout 兜底：远端进程卡住时不能让 SSH 线程无限挂起
        const timeout_s: u64 = @as(u64, @intFromFloat(self.duration_s)) + 120;
        const remote_cmd = buildRemoteCapacityCommand(self.allocator, .{
            .remote_bin = self.zl_cfg.cluster.remote_bin,
            .mode = &mode_char,
            .conns = self.assigned_conns,
            .duration_s = self.duration_s,
            .interval_s = self.interval_s,
            .bind_ip = self.endpoint.bind_ip,
            .url = self.url,
            .timeout_s = timeout_s,
        }) catch {
            std.debug.print("  [!] {s}: 远端命令拼装失败\n", .{self.endpoint.ssh_host});
            return;
        };
        defer self.allocator.free(remote_cmd);

        const res = cluster.execSsh(self.allocator, self.zl_cfg.cluster.bind_ip, self.endpoint.ssh_host, remote_cmd, .{ .host_key_policy = self.zl_cfg.cluster.host_key_policy }) catch |err| {
            std.debug.print("  [!] {s}: ssh 执行失败: {any}\n", .{ self.endpoint.ssh_host, err });
            return;
        };
        defer self.allocator.free(res.stdout);
        defer self.allocator.free(res.stderr);

        const raw_output = if (std.mem.indexOfScalar(u8, res.stdout, '{') != null) res.stdout else res.stderr;
        const json_start = std.mem.indexOfScalar(u8, raw_output, '{') orelse {
            const diag = remote_exec.diagnostics(self.allocator, res, "远端应答无有效 JSON");
            defer if (diag) |d| self.allocator.free(d);
            std.debug.print("  [!] {s}: {s}\n", .{ self.endpoint.ssh_host, diag orelse "远端应答无有效 JSON" });
            return;
        };
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw_output[json_start..], .{}) catch |err| {
            std.debug.print("  [!] {s}: 远端 JSON 解析失败: {any}\n", .{ self.endpoint.ssh_host, err });
            return;
        };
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
        if (first.object.get("connect_failures")) |v| {
            if (v == .integer) self.result.connect_failures = @intCast(v.integer);
        }
        if (first.object.get("reconnects")) |v| {
            if (v == .integer) self.result.reconnects = @intCast(v.integer);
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
            'C' => "Scenario C (Full Saturation Churn)",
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
        agg.connect_failures += r.connect_failures;
        agg.connect_pending_timeout += r.connect_pending_timeout;
        agg.reconnects += r.reconnects;
        agg.connect_rate += r.connect_rate;
        for (r.errno_counts, 0..) |v, i| agg.errno_counts[i] += v;
        agg.errno_other += r.errno_other;
        if (r.p99_ms > max_p99) max_p99 = r.p99_ms;
        if (!r.success) agg.success = false;
    }
    agg.p99_ms = max_p99;
    agg.sla_verdict = if (agg.success) "PASS" else "FAIL";

    return agg;
}

test "capacity: buildRemoteCapacityCommand quotes every variable arg" {
    const gpa = std.testing.allocator;
    const cmd = try buildRemoteCapacityCommand(gpa, .{
        .remote_bin = "/usr/local/bin/zlbench",
        .mode = "A",
        .conns = 1000,
        .duration_s = 30,
        .interval_s = 5,
        .bind_ip = "192.168.2.31",
        .url = "http://192.168.2.148:8080/",
        .timeout_s = 150,
    });
    defer gpa.free(cmd);
    try std.testing.expectEqualStrings(
        "timeout 150 '/usr/local/bin/zlbench' 'capacity' '-s' 'A' '-c' '1000' '-d' '30.0s' '--interval' '5.0s' '-b' '192.168.2.31' '--json' 'http://192.168.2.148:8080/'",
        cmd,
    );

    // 注入面：URL 里的单引号被白名单直接拒（不可能进命令）
    try std.testing.expectError(error.UnsafeUrl, buildRemoteCapacityCommand(gpa, .{
        .remote_bin = "z",
        .mode = "A",
        .conns = 1,
        .duration_s = 1,
        .interval_s = 1,
        .bind_ip = "1.2.3.4",
        .url = "http://x/'; rm -rf /; '",
        .timeout_s = 5,
    }));
    // 配置面（bind_ip）含单引号时必须被 '\'' 序列安全转义而不是逃逸
    const q = try buildRemoteCapacityCommand(gpa, .{
        .remote_bin = "z",
        .mode = "A",
        .conns = 1,
        .duration_s = 1,
        .interval_s = 1,
        .bind_ip = "1.2.3.4'x",
        .url = "http://x/",
        .timeout_s = 5,
    });
    defer gpa.free(q);
    try std.testing.expect(std.mem.indexOf(u8, q, "'\\''") != null);
}
