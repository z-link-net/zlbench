const std = @import("std");
pub const cli = @import("../cli.zig");
pub const config_mod = @import("../config/config.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
pub const time = @import("../stats/time.zig");
pub const metrics = @import("../stats/metrics.zig");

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

    pub fn parse(s: []const u8) ?ChaosType {
        if (std.ascii.eqlIgnoreCase(s, "kill")) return .kill;
        if (std.ascii.eqlIgnoreCase(s, "stall")) return .stall;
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
};

fn probeHttp(allocator: std.mem.Allocator, target_url: cli.ParsedUrl, bind_ip_opt: ?[]const u8) bool {
    var sa: c.sockaddr_in = std.mem.zeroes(c.sockaddr_in);
    sa.sin_family = c.AF_INET;
    sa.sin_port = std.mem.nativeToBig(u16, target_url.port);
    const ip_z = std.fmt.allocPrintSentinel(allocator, "{s}", .{target_url.host}, 0) catch return false;
    defer allocator.free(ip_z);
    if (c.inet_pton(c.AF_INET, ip_z.ptr, &sa.sin_addr) <= 0) return false;

    const sock = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    if (sock < 0) return false;
    defer _ = c.close(sock);

    // 设置超时 1 秒
    var tv: c.struct_timeval = .{ .tv_sec = 1, .tv_usec = 0 };
    _ = c.setsockopt(sock, c.SOL_SOCKET, c.SO_RCVTIMEO, &tv, @sizeOf(c.struct_timeval));
    _ = c.setsockopt(sock, c.SOL_SOCKET, c.SO_SNDTIMEO, &tv, @sizeOf(c.struct_timeval));

    if (bind_ip_opt) |bip| {
        if (bip.len > 0) {
            var bsa: c.sockaddr_in = std.mem.zeroes(c.sockaddr_in);
            bsa.sin_family = c.AF_INET;
            const bip_z = std.fmt.allocPrintSentinel(allocator, "{s}", .{bip}, 0) catch return false;
            defer allocator.free(bip_z);
            if (c.inet_pton(c.AF_INET, bip_z.ptr, &bsa.sin_addr) > 0) {
                _ = c.bind(sock, @ptrCast(&bsa), @sizeOf(c.sockaddr_in));
            }
        }
    }

    if (c.connect(sock, @ptrCast(&sa), @sizeOf(c.sockaddr_in)) != 0) return false;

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

    var target_sa: c.sockaddr_in = std.mem.zeroes(c.sockaddr_in);
    target_sa.sin_family = c.AF_INET;
    target_sa.sin_port = std.mem.nativeToBig(u16, target_url.port);
    const ip_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{target_url.host}, 0);
    defer allocator.free(ip_z);
    if (c.inet_pton(c.AF_INET, ip_z.ptr, &target_sa.sin_addr) <= 0) return error.InvalidAddress;

    var bind_sa: ?c.sockaddr_in = null;
    if (bind_ip_opt) |bip| {
        if (bip.len > 0) {
            var b: c.sockaddr_in = std.mem.zeroes(c.sockaddr_in);
            b.sin_family = c.AF_INET;
            const bip_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{bip}, 0);
            defer allocator.free(bip_z);
            if (c.inet_pton(c.AF_INET, bip_z.ptr, &b.sin_addr) > 0) bind_sa = b;
        }
    }

    std.debug.print(">>> [Phase 1] Establishing {d} active connections...\n", .{concurrency});
    var established: usize = 0;
    var tv: c.struct_timeval = .{ .tv_sec = 2, .tv_usec = 0 };
    const one: c_int = 1;

    for (0..concurrency) |i| {
        const s = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
        if (s < 0) {
            socks[i] = -1;
            continue;
        }
        _ = c.setsockopt(s, c.SOL_SOCKET, c.SO_RCVTIMEO, &tv, @sizeOf(c.struct_timeval));
        _ = c.setsockopt(s, c.SOL_SOCKET, c.SO_SNDTIMEO, &tv, @sizeOf(c.struct_timeval));
        _ = c.setsockopt(s, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));

        if (bind_sa) |*bsa| {
            _ = c.bind(s, @ptrCast(bsa), @sizeOf(c.sockaddr_in));
        }
        if (c.connect(s, @ptrCast(&target_sa), @sizeOf(c.sockaddr_in)) == 0) {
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
                if (probeHttp(allocator, target_url, bind_ip_opt)) {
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
    }

    return res;
}

pub fn printChaosJson(res: ChaosResult) !void {
    std.debug.print(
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
}
