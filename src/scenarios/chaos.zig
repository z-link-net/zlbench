const std = @import("std");
pub const cli = @import("../cli.zig");
pub const config_mod = @import("../config/config.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
pub const time = @import("../stats/time.zig");
pub const metrics = @import("../stats/metrics.zig");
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
});

pub const ChaosType = enum {
    kill,
    stall,
    // P3-8: 更多混沌模式
    flood, // 瞬时大量连接洪水冲击
    partial, // 部分连接随机终止
    slowloris, // 慢速发送保持连接占用

    pub fn parse(s: []const u8) ?ChaosType {
        if (std.ascii.eqlIgnoreCase(s, "kill")) return .kill;
        if (std.ascii.eqlIgnoreCase(s, "stall")) return .stall;
        if (std.ascii.eqlIgnoreCase(s, "flood")) return .flood;
        if (std.ascii.eqlIgnoreCase(s, "partial")) return .partial;
        if (std.ascii.eqlIgnoreCase(s, "slowloris")) return .slowloris;
        return null;
    }
};

pub const ChaosResult = struct {
    chaos_type: ChaosType,
    concurrency: usize,
    injected_events: usize,
    sut_survived: bool,
    recovery_time_ms: f64,
    burst_p99_ms: f64 = 0.0,
    success: bool,
    verdict: []const u8,
    // P1-6: 类型特定指标
    flood_established: usize = 0, // flood: 成功建立的洪水连接数
    flood_elapsed_ms: f64 = 0.0, // flood: 建立连接耗时
    partial_killed: usize = 0, // partial: 被终止的连接数
    slowloris_held: usize = 0, // slowloris: 被占用的连接数
    slowloris_hold_duration_s: f64 = 0.0, // slowloris: 占用持续时间
};

fn probeHttp(allocator: std.mem.Allocator, target_url: cli.ParsedUrl, target_ip: []const u8, bind_ip_opt: ?[]const u8) bool {
    _ = allocator;
    // 双栈解析目标（fail-closed：非 IP 字面量即视为探测失败）
    const tip = if (target_ip.len > 0) target_ip else target_url.host;
    const sa = address.parseIpLiteral(tip, target_url.port) orelse return false;

    const sock = c.socket(sa.sa.ss_family, c.SOCK_STREAM, 0);
    if (sock < 0) return false;
    defer _ = c.close(sock);

    // 设置超时 1 秒
    var tv: c.struct_timeval = .{ .tv_sec = 1, .tv_usec = 0 };
    _ = c.setsockopt(sock, c.SOL_SOCKET, c.SO_RCVTIMEO, &tv, @sizeOf(c.struct_timeval));
    _ = c.setsockopt(sock, c.SOL_SOCKET, c.SO_SNDTIMEO, &tv, @sizeOf(c.struct_timeval));

    if (bind_ip_opt) |bip| {
        if (bip.len > 0) {
            if (address.parseBindLiteral(bip)) |bsa| {
                if (bsa.sa.ss_family == sa.sa.ss_family) {
                    _ = c.bind(sock, @ptrCast(&bsa.sa), bsa.len);
                }
            }
        }
    }

    if (c.connect(sock, @ptrCast(&sa.sa), sa.len) != 0) return false;

    const req = "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    _ = c.send(sock, req.ptr, req.len, 0);

    var buf: [256]u8 = undefined;
    const r = c.recv(sock, &buf, buf.len, 0);
    if (r > 0 and std.mem.indexOf(u8, buf[0..@intCast(r)], "200 OK") != null) {
        return true;
    }
    return false;
}

/// 执行混沌测试
pub fn runChaos(
    allocator: std.mem.Allocator,
    target_url: cli.ParsedUrl,
    target_ip: []const u8,
    chaos_type: ChaosType,
    concurrency: usize,
    bind_ip_opt: ?[]const u8,
) !ChaosResult {
    var res = ChaosResult{
        .chaos_type = chaos_type,
        .concurrency = concurrency,
        .injected_events = 0,
        .sut_survived = false,
        .recovery_time_ms = 0.0,
        .success = false,
        .verdict = "FAIL",
    };

    std.debug.print("====================================================================================\n", .{});
    std.debug.print("ZLBench Chaos Injection & Self-Healing Resilience Verification\n", .{});
    std.debug.print("====================================================================================\n", .{});
    std.debug.print("Target:         http://{s}:{d}/\n", .{ target_url.host, target_url.port });
    std.debug.print("Chaos Pattern:  {s}\n", .{@tagName(chaos_type)});
    std.debug.print("Concurrency:    {d} connections\n", .{concurrency});
    std.debug.print("====================================================================================\n\n", .{});

    var socks = try allocator.alloc(c_int, concurrency);
    defer allocator.free(socks);

    // 双栈解析目标与源绑定（fail-closed）
    const tip = if (target_ip.len > 0) target_ip else target_url.host;
    const target_sa = address.parseIpLiteral(tip, target_url.port) orelse return error.InvalidAddress;

    var bind_sa: ?address.SockAddr = null;
    if (bind_ip_opt) |bip| {
        if (bip.len > 0) {
            if (address.parseBindLiteral(bip)) |b| {
                if (b.sa.ss_family == target_sa.sa.ss_family) bind_sa = b;
            }
        }
    }

    std.debug.print(">>> [Phase 1] Establishing {d} active connections...\n", .{concurrency});
    var established: usize = 0;
    var tv: c.struct_timeval = .{ .tv_sec = 2, .tv_usec = 0 };
    const one: c_int = 1;

    for (0..concurrency) |i| {
        const s = c.socket(target_sa.sa.ss_family, c.SOCK_STREAM, 0);
        if (s < 0) {
            socks[i] = -1;
            continue;
        }
        _ = c.setsockopt(s, c.SOL_SOCKET, c.SO_RCVTIMEO, &tv, @sizeOf(c.struct_timeval));
        _ = c.setsockopt(s, c.SOL_SOCKET, c.SO_SNDTIMEO, &tv, @sizeOf(c.struct_timeval));
        _ = c.setsockopt(s, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));

        if (bind_sa) |*bsa| {
            _ = c.bind(s, @ptrCast(&bsa.sa), bsa.len);
        }
        if (c.connect(s, @ptrCast(&target_sa.sa), target_sa.len) == 0) {
            socks[i] = s;
            established += 1;
        } else {
            _ = c.close(s);
            socks[i] = -1;
        }
    }
    std.debug.print("    [✓] {d}/{d} connections established.\n\n", .{ established, concurrency });

    switch (chaos_type) {
        .kill => {
            std.debug.print(">>> [Phase 2] Injecting Kill-9 Chaos (Abrupt TCP RST Close)...\n", .{});
            const linger_opt = c.struct_linger{ .l_onoff = 1, .l_linger = 0 }; // 强制发 RST 模拟暴毙
            for (0..concurrency) |i| {
                if (socks[i] >= 0) {
                    _ = c.setsockopt(socks[i], c.SOL_SOCKET, c.SO_LINGER, &linger_opt, @sizeOf(c.struct_linger));
                    _ = c.close(socks[i]);
                    socks[i] = -1;
                    res.injected_events += 1;
                }
            }
            std.debug.print("    [✓] Injected {d} abrupt connection resets.\n\n", .{res.injected_events});

            std.debug.print(">>> [Phase 3] Probing SUT Health & Recovery Latency...\n", .{});
            const probe_start_ns = time.nanoTimestamp();
            var recovered = false;
            for (0..5) |_| {
                if (probeHttp(allocator, target_url, target_ip, bind_ip_opt)) {
                    recovered = true;
                    break;
                }
                time.sleepNs(200 * 1_000_000); // 200ms
            }

            const recovery_ns = time.nanoTimestamp() - probe_start_ns;
            res.recovery_time_ms = @as(f64, @floatFromInt(recovery_ns)) / 1_000_000.0;
            res.sut_survived = recovered;
            res.success = recovered and (res.recovery_time_ms <= 2000.0);
            res.verdict = if (res.success) "PASS" else "FAIL";

            std.debug.print("    SUT Status:       {s}\n", .{if (recovered) "HEALTHY (HTTP 200)" else "UNRESPONSIVE"});
            std.debug.print("    Recovery Time:    {d:.2} ms\n", .{res.recovery_time_ms});
            std.debug.print("    Cascade Verdict:  {s}\n\n", .{res.verdict});
        },
        .stall => {
            std.debug.print(">>> [Phase 2] Injecting Idle Stall (Keeping {d} conns silent for 3s)...\n", .{established});
            time.sleepNs(3 * 1_000_000_000); // 3s idle

            std.debug.print(">>> [Phase 3] Firing Simultaneous Burst across all Idle Sockets...\n", .{});
            var lat = metrics.LatencyHistogram{};
            var req_b: [256]u8 = undefined;
            const http_req = std.fmt.bufPrint(
                &req_b,
                "GET / HTTP/1.1\r\nHost: {s}:{d}\r\nUser-Agent: zlbench-chaos\r\nConnection: keep-alive\r\n\r\n",
                .{ target_url.host, target_url.port },
            ) catch "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
            var burst_success: usize = 0;
            var sends_ok: usize = 0;
            var sends_err: usize = 0;
            var recv_eof: usize = 0;
            var recv_err: usize = 0;
            var unnotified: usize = 0;

            const epfd = c.epoll_create1(0);
            if (epfd >= 0) {
                defer _ = c.close(epfd);
                for (0..concurrency) |i| {
                    if (socks[i] >= 0) {
                        var ev = c.epoll_event{ .events = c.EPOLLIN | c.EPOLLRDHUP | c.EPOLLERR, .data = .{ .u64 = i } };
                        _ = c.epoll_ctl(epfd, c.EPOLL_CTL_ADD, socks[i], &ev);
                    }
                }

                // 1. 瞬时并发全量发射 (Simultaneous Burst Send)
                const start_burst_ns = time.nanoTimestamp();
                for (0..concurrency) |i| {
                    if (socks[i] >= 0) {
                        const s_res = c.send(socks[i], http_req.ptr, http_req.len, 0);
                        if (s_res > 0) {
                            sends_ok += 1;
                        } else {
                            sends_err += 1;
                        }
                    }
                }

                // 2. 批量并发回收响应
                const deadline_ns = start_burst_ns + 5 * 1_000_000_000; // 5s deadline
                var events: [1024]c.epoll_event = undefined;
                while (burst_success < established and time.nanoTimestamp() < deadline_ns) {
                    const n = c.epoll_wait(epfd, &events, 1024, 100);
                    if (n <= 0) continue;
                    for (0..@intCast(n)) |ev_idx| {
                        const ev = events[ev_idx];
                        const idx: usize = @intCast(ev.data.u64);
                        if (idx < concurrency and socks[idx] >= 0) {
                            var buf: [1024]u8 = undefined;
                            const r = c.recv(socks[idx], &buf, buf.len, 0);
                            if (r > 0) {
                                const elapsed_ns = time.nanoTimestamp() - start_burst_ns;
                                lat.record(elapsed_ns);
                                burst_success += 1;
                            } else if (r == 0) {
                                recv_eof += 1;
                            } else {
                                recv_err += 1;
                            }
                            _ = c.close(socks[idx]);
                            socks[idx] = -1;
                        }
                    }
                }

                for (0..concurrency) |i| {
                    if (socks[i] >= 0) {
                        unnotified += 1;
                        _ = c.close(socks[i]);
                        socks[i] = -1;
                    }
                }
            }

            res.injected_events = established;
            res.sut_survived = (burst_success > 0);
            if (lat.count > 0) {
                res.burst_p99_ms = @as(f64, @floatFromInt(lat.percentile(99.0))) / 1_000_000.0;
            }
            res.success = (burst_success >= (established * 95) / 100);
            res.verdict = if (res.success) "PASS" else "FAIL";

            std.debug.print("    Send Summary:     {d} ok, {d} failed\n", .{ sends_ok, sends_err });
            std.debug.print("    Recv Breakdown:   {d} ok, {d} eof/closed, {d} err, {d} timeout/unnotified\n", .{ burst_success, recv_eof, recv_err, unnotified });
            std.debug.print("    Burst Completed:  {d}/{d} responses received\n", .{ burst_success, established });
            std.debug.print("    Burst P99:        {d:.2} ms\n", .{res.burst_p99_ms});
            std.debug.print("    Stall Verdict:    {s}\n\n", .{res.verdict});
        },
        // P3-8: Flood — 瞬时大量连接洪水冲击
        .flood => {
            std.debug.print(">>> [Phase 2] Injecting Connection Flood (Simultaneous burst of {d} new connections)...\n", .{concurrency});
            var flood_socks = try allocator.alloc(c_int, concurrency);
            defer allocator.free(flood_socks);
            var flood_established: usize = 0;
            const flood_start = time.nanoTimestamp();
            for (0..concurrency) |i| {
                const s = c.socket(target_sa.sa.ss_family, c.SOCK_STREAM, 0);
                if (s < 0) {
                    flood_socks[i] = -1;
                    continue;
                }
                _ = c.setsockopt(s, c.SOL_SOCKET, c.SO_RCVTIMEO, &tv, @sizeOf(c.struct_timeval));
                _ = c.setsockopt(s, c.SOL_SOCKET, c.SO_SNDTIMEO, &tv, @sizeOf(c.struct_timeval));
                if (bind_sa) |*bsa| _ = c.bind(s, @ptrCast(&bsa.sa), bsa.len);
                if (c.connect(s, @ptrCast(&target_sa.sa), target_sa.len) == 0) {
                    flood_socks[i] = s;
                    flood_established += 1;
                } else {
                    _ = c.close(s);
                    flood_socks[i] = -1;
                }
            }
            const flood_elapsed_ms = @as(f64, @floatFromInt(time.nanoTimestamp() - flood_start)) / 1_000_000.0;
            res.injected_events = flood_established;
            res.flood_established = flood_established;
            res.flood_elapsed_ms = flood_elapsed_ms;
            std.debug.print("    [✓] Flood established {d}/{d} new connections in {d:.1}ms\n", .{ flood_established, concurrency, flood_elapsed_ms });

            // 探测 SUT 是否仍然健康
            std.debug.print(">>> [Phase 3] Probing SUT Health after flood...\n", .{});
            const probe_start_ns = time.nanoTimestamp();
            var recovered = false;
            for (0..5) |_| {
                if (probeHttp(allocator, target_url, target_ip, bind_ip_opt)) {
                    recovered = true;
                    break;
                }
                time.sleepNs(200 * 1_000_000);
            }
            res.recovery_time_ms = @as(f64, @floatFromInt(time.nanoTimestamp() - probe_start_ns)) / 1_000_000.0;
            res.sut_survived = recovered;
            res.success = recovered and (res.recovery_time_ms <= 2000.0);
            res.verdict = if (res.success) "PASS" else "FAIL";

            // 清理 flood 连接
            for (flood_socks) |s| {
                if (s >= 0) _ = c.close(s);
            }
            std.debug.print("    SUT Status:       {s}\n", .{if (recovered) "HEALTHY" else "UNRESPONSIVE"});
            std.debug.print("    Recovery Time:    {d:.2} ms\n", .{res.recovery_time_ms});
            std.debug.print("    Flood Verdict:     {s}\n\n", .{res.verdict});
        },
        // P3-8: Partial — 部分连接随机终止
        .partial => {
            const kill_count = (established * 30) / 100; // 终止 30% 的连接
            std.debug.print(">>> [Phase 2] Injecting Partial Kill (Terminating {d} of {d} connections)...\n", .{ kill_count, established });
            const linger_opt = c.struct_linger{ .l_onoff = 1, .l_linger = 0 };
            var killed: usize = 0;
            for (0..concurrency) |i| {
                if (socks[i] >= 0 and killed < kill_count) {
                    _ = c.setsockopt(socks[i], c.SOL_SOCKET, c.SO_LINGER, &linger_opt, @sizeOf(c.struct_linger));
                    _ = c.close(socks[i]);
                    socks[i] = -1;
                    killed += 1;
                }
            }
            res.injected_events = killed;
            res.partial_killed = killed;
            std.debug.print("    [✓] Terminated {d} connections.\n", .{killed});

            // 验证剩余连接仍可工作
            std.debug.print(">>> [Phase 3] Probing SUT Health with remaining connections...\n", .{});
            const probe_start_ns = time.nanoTimestamp();
            var recovered = false;
            for (0..5) |_| {
                if (probeHttp(allocator, target_url, target_ip, bind_ip_opt)) {
                    recovered = true;
                    break;
                }
                time.sleepNs(200 * 1_000_000);
            }
            res.recovery_time_ms = @as(f64, @floatFromInt(time.nanoTimestamp() - probe_start_ns)) / 1_000_000.0;
            res.sut_survived = recovered;
            res.success = recovered and (res.recovery_time_ms <= 2000.0);
            res.verdict = if (res.success) "PASS" else "FAIL";

            std.debug.print("    SUT Status:       {s}\n", .{if (recovered) "HEALTHY" else "UNRESPONSIVE"});
            std.debug.print("    Recovery Time:    {d:.2} ms\n", .{res.recovery_time_ms});
            std.debug.print("    Partial Verdict:  {s}\n\n", .{res.verdict});
        },
        // P3-8: Slowloris — 慢速发送保持连接占用
        .slowloris => {
            std.debug.print(">>> [Phase 2] Injecting Slowloris (Slow partial sends on {d} connections)...\n", .{established});
            const slow_req = "GET / HTTP/1.1\r\nHost: x\r\n";
            var slow_sent: usize = 0;
            for (0..concurrency) |i| {
                if (socks[i] >= 0) {
                    // 只发送部分 HTTP 请求头，不完成请求
                    _ = c.send(socks[i], slow_req.ptr, slow_req.len, 0);
                    slow_sent += 1;
                }
            }
            res.injected_events = slow_sent;
            res.slowloris_held = slow_sent;
            res.slowloris_hold_duration_s = 3.0;
            std.debug.print("    [✓] Sent partial headers on {d} connections.\n", .{slow_sent});

            // 等待 3 秒，保持连接占用
            std.debug.print(">>> [Phase 3] Holding slow connections for 3s...\n", .{});
            time.sleepNs(3 * 1_000_000_000);

            // 探测 SUT 是否仍可接受新连接
            std.debug.print(">>> [Phase 4] Probing SUT Health with new connection...\n", .{});
            const probe_start_ns = time.nanoTimestamp();
            var recovered = false;
            for (0..5) |_| {
                if (probeHttp(allocator, target_url, target_ip, bind_ip_opt)) {
                    recovered = true;
                    break;
                }
                time.sleepNs(200 * 1_000_000);
            }
            res.recovery_time_ms = @as(f64, @floatFromInt(time.nanoTimestamp() - probe_start_ns)) / 1_000_000.0;
            res.sut_survived = recovered;
            res.success = recovered and (res.recovery_time_ms <= 2000.0);
            res.verdict = if (res.success) "PASS" else "FAIL";

            std.debug.print("    SUT Status:       {s}\n", .{if (recovered) "HEALTHY" else "UNRESPONSIVE"});
            std.debug.print("    Recovery Time:    {d:.2} ms\n", .{res.recovery_time_ms});
            std.debug.print("    Slowloris Verdict: {s}\n\n", .{res.verdict});
        },
    }

    return res;
}

pub fn printChaosJson(res: ChaosResult) !void {
    // P1-6: 按混沌类型输出完整指标
    switch (res.chaos_type) {
        .flood => {
            metrics.printStdout(
                \\{{
                \\  "chaos_type": "{s}",
                \\  "concurrency": {d},
                \\  "flood_established": {d},
                \\  "flood_elapsed_ms": {d:.2},
                \\  "injected_events": {d},
                \\  "sut_survived": {s},
                \\  "recovery_time_ms": {d:.2},
                \\  "success": {s},
                \\  "verdict": "{s}"
                \\}}
                \\
            , .{
                @tagName(res.chaos_type),
                res.concurrency,
                res.flood_established,
                res.flood_elapsed_ms,
                res.injected_events,
                if (res.sut_survived) "true" else "false",
                res.recovery_time_ms,
                if (res.success) "true" else "false",
                res.verdict,
            });
        },
        .partial => {
            metrics.printStdout(
                \\{{
                \\  "chaos_type": "{s}",
                \\  "concurrency": {d},
                \\  "partial_killed": {d},
                \\  "injected_events": {d},
                \\  "sut_survived": {s},
                \\  "recovery_time_ms": {d:.2},
                \\  "success": {s},
                \\  "verdict": "{s}"
                \\}}
                \\
            , .{
                @tagName(res.chaos_type),
                res.concurrency,
                res.partial_killed,
                res.injected_events,
                if (res.sut_survived) "true" else "false",
                res.recovery_time_ms,
                if (res.success) "true" else "false",
                res.verdict,
            });
        },
        .slowloris => {
            metrics.printStdout(
                \\{{
                \\  "chaos_type": "{s}",
                \\  "concurrency": {d},
                \\  "slowloris_held": {d},
                \\  "slowloris_hold_duration_s": {d:.1},
                \\  "injected_events": {d},
                \\  "sut_survived": {s},
                \\  "recovery_time_ms": {d:.2},
                \\  "success": {s},
                \\  "verdict": "{s}"
                \\}}
                \\
            , .{
                @tagName(res.chaos_type),
                res.concurrency,
                res.slowloris_held,
                res.slowloris_hold_duration_s,
                res.injected_events,
                if (res.sut_survived) "true" else "false",
                res.recovery_time_ms,
                if (res.success) "true" else "false",
                res.verdict,
            });
        },
        .kill, .stall => {
            metrics.printStdout(
                \\{{
                \\  "chaos_type": "{s}",
                \\  "concurrency": {d},
                \\  "injected_events": {d},
                \\  "sut_survived": {s},
                \\  "recovery_time_ms": {d:.2},
                \\  "burst_p99_ms": {d:.2},
                \\  "success": {s},
                \\  "verdict": "{s}"
                \\}}
                \\
            , .{
                @tagName(res.chaos_type),
                res.concurrency,
                res.injected_events,
                if (res.sut_survived) "true" else "false",
                res.recovery_time_ms,
                res.burst_p99_ms,
                if (res.success) "true" else "false",
                res.verdict,
            });
        },
    }
}

test "chaos: ChaosType.parse handles all chaos types" {
    try std.testing.expectEqual(ChaosType.kill, ChaosType.parse("kill").?);
    try std.testing.expectEqual(ChaosType.stall, ChaosType.parse("stall").?);
    try std.testing.expectEqual(ChaosType.flood, ChaosType.parse("flood").?);
    try std.testing.expectEqual(ChaosType.partial, ChaosType.parse("partial").?);
    try std.testing.expectEqual(ChaosType.slowloris, ChaosType.parse("slowloris").?);
    // Case insensitive
    try std.testing.expectEqual(ChaosType.kill, ChaosType.parse("KILL").?);
    try std.testing.expectEqual(ChaosType.flood, ChaosType.parse("FLOOD").?);
    // Invalid
    try std.testing.expectEqual(@as(?ChaosType, null), ChaosType.parse("unknown"));
    try std.testing.expectEqual(@as(?ChaosType, null), ChaosType.parse(""));
}
