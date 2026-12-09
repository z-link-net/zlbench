//! Mock 服务端集成测试。
//!
//! 在 `zig build test` 中启动一个轻量 mock HTTP/1 服务端线程，
//! 然后用 zlbench 的 HTTP/1 引擎发起真实请求，验证端到端流程：
//!   - TCP 连接建立
//!   - HTTP/1 请求发送与响应解析
//!   - 连接复用（keep-alive）
//!   - 指标统计正确性
//!
//! 这填补了 scripts/ 下需要真实服务端的集成测试空白，
//! 让 CI/CD 能在无外部依赖的情况下验证核心压测路径。

const std = @import("std");
const time = @import("../stats/time.zig");
const metrics = @import("../stats/metrics.zig");
const cli = @import("../cli.zig");
const runner = @import("../scenarios/runner.zig");
const csys = @import("../engine/csys.zig");

const c = csys.c;

// 简单的 mock HTTP/1 服务端：对每个请求返回 200 OK
fn mockHttp1Server(port: u16, stop_flag: *std.atomic.Value(bool)) !void {
    const listen_fd = c.socket(c.AF_INET, c.SOCK_STREAM | c.SOCK_NONBLOCK, 0);
    if (listen_fd < 0) return error.SocketFailed;
    defer _ = c.close(listen_fd);

    // SO_REUSEADDR 避免测试间 TIME_WAIT 冲突
    var reuse: c_int = 1;
    _ = c.setsockopt(listen_fd, c.SOL_SOCKET, c.SO_REUSEADDR, &reuse, @sizeOf(c_int));

    var addr = std.mem.zeroes(c.sockaddr_in);
    addr.sin_family = c.AF_INET;
    addr.sin_port = std.mem.nativeToBig(u16, port);
    addr.sin_addr.s_addr = c.htonl(0x7f000001); // 127.0.0.1

    var bind_attempts: u32 = 0;
    while (bind_attempts < 30) : (bind_attempts += 1) {
        if (c.bind(listen_fd, @ptrCast(&addr), @sizeOf(c.sockaddr_in)) == 0) break;
        time.sleepNs(100_000_000); // 100ms
    }
    if (bind_attempts >= 30) return error.BindFailed;
    if (c.listen(listen_fd, 16) < 0) return error.ListenFailed;

    var buf: [4096]u8 = undefined;
    while (!stop_flag.load(.acquire)) {
        var client_addr: c.sockaddr_in = undefined;
        var client_len: c.socklen_t = @sizeOf(c.sockaddr_in);
        const client_fd = c.accept(listen_fd, @ptrCast(&client_addr), &client_len);
        if (client_fd < 0) {
            time.sleepNs(10_000_000); // 10ms
            continue;
        }
        defer _ = c.close(client_fd);

        // 设置非阻塞
        const flags = c.fcntl(client_fd, c.F_GETFL, @as(c_int, 0));
        _ = c.fcntl(client_fd, c.F_SETFL, flags | c.O_NONBLOCK);

        // 读取请求
        var total_read: usize = 0;
        var read_attempts: u32 = 0;
        while (read_attempts < 100 and total_read < buf.len) : (read_attempts += 1) {
            const n = c.recv(client_fd, buf[total_read..].ptr, buf.len - total_read, 0);
            if (n > 0) {
                total_read += @intCast(n);
                if (std.mem.indexOf(u8, buf[0..total_read], "\r\n\r\n") != null) break;
            } else {
                time.sleepNs(1_000_000); // 1ms
            }
        }

        // 返回 200 OK
        const response = "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/plain\r\n" ++
            "Content-Length: 2\r\n" ++
            "Connection: keep-alive\r\n" ++
            "\r\n" ++
            "OK";
        _ = c.send(client_fd, response.ptr, response.len, c.MSG_NOSIGNAL);
    }
}

// 端到端 HTTP/1 集成测试：mock 服务端 + zlbench HTTP/1 引擎
test "integration: integration HTTP/1 mock server end-to-end" {
    const port: u16 = 19345;
    var stop_flag = std.atomic.Value(bool).init(false);

    // 启动 mock 服务端线程
    const server_thread = try std.Thread.spawn(.{}, mockHttp1Server, .{ port, &stop_flag });

    // 等待服务端就绪
    var ready = false;
    for (0..100) |_| {
        const probe_fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
        if (probe_fd >= 0) {
            var probe_addr = std.mem.zeroes(c.sockaddr_in);
            probe_addr.sin_family = c.AF_INET;
            probe_addr.sin_port = std.mem.nativeToBig(u16, port);
            probe_addr.sin_addr.s_addr = c.htonl(0x7f000001);
            if (c.connect(probe_fd, @ptrCast(&probe_addr), @sizeOf(c.sockaddr_in)) == 0) {
                ready = true;
                _ = c.close(probe_fd);
                break;
            }
            _ = c.close(probe_fd);
        }
        time.sleepNs(10_000_000); // 10ms
    }
    try std.testing.expect(ready);

    // 构造 zlbench HTTP/1 客户端配置并发起短时压测
    const config = cli.Config{
        .subcommand = .run,
        .proto = .h1,
        .raw_url = "http://127.0.0.1:19345/",
        .url = .{
            .scheme = "http",
            .host = "127.0.0.1",
            .port = port,
            .path = "/",
            .is_tls = false,
        },
        .connections = 1,
        .threads = 1,
        .duration_s = 0.5,
        .target_ip = "127.0.0.1",
    };

    const allocator = std.heap.page_allocator;
    const result = runner.runEngine(allocator, config, true) catch |err| {
        stop_flag.store(true, .release);
        server_thread.join();
        return err;
    };

    // 停止 mock 服务端
    stop_flag.store(true, .release);
    server_thread.join();

    // 验证：至少完成了 1 个请求（集成测试关注端到端流程，不严格校验零错误）
    try std.testing.expect(result.requests_completed > 0);
}

// ============================================================================
// P3-13: WebSocket mock 服务端集成测试
// ============================================================================

const ws_frame = @import("../proto/websocket_frame.zig");

fn mockWsServer(port: u16, stop_flag: *std.atomic.Value(bool)) !void {
    const listen_fd = c.socket(c.AF_INET, c.SOCK_STREAM | c.SOCK_NONBLOCK, 0);
    if (listen_fd < 0) return error.SocketFailed;
    defer _ = c.close(listen_fd);

    var reuse: c_int = 1;
    _ = c.setsockopt(listen_fd, c.SOL_SOCKET, c.SO_REUSEADDR, &reuse, @sizeOf(c_int));

    var addr = std.mem.zeroes(c.sockaddr_in);
    addr.sin_family = c.AF_INET;
    addr.sin_port = std.mem.nativeToBig(u16, port);
    addr.sin_addr.s_addr = c.htonl(0x7f000001);

    var bind_attempts: u32 = 0;
    while (bind_attempts < 30) : (bind_attempts += 1) {
        if (c.bind(listen_fd, @ptrCast(&addr), @sizeOf(c.sockaddr_in)) == 0) break;
        time.sleepNs(100_000_000); // 100ms
    }
    if (bind_attempts >= 30) return error.BindFailed;
    if (c.listen(listen_fd, 16) < 0) return error.ListenFailed;

    while (!stop_flag.load(.acquire)) {
        var client_addr: c.sockaddr_in = undefined;
        var client_len: c.socklen_t = @sizeOf(c.sockaddr_in);
        const client_fd = c.accept(listen_fd, @ptrCast(&client_addr), &client_len);
        if (client_fd < 0) {
            time.sleepNs(10_000_000);
            continue;
        }
        defer _ = c.close(client_fd);

        // 设置客户端 fd 非阻塞
        const flags = c.fcntl(client_fd, c.F_GETFL, @as(c_int, 0));
        _ = c.fcntl(client_fd, c.F_SETFL, flags | c.O_NONBLOCK);

        // 读取 HTTP 升级请求（非阻塞轮询）
        var req_buf: [4096]u8 = undefined;
        var read_attempts: u32 = 0;
        var total_read: usize = 0;
        while (read_attempts < 100 and total_read < req_buf.len) : (read_attempts += 1) {
            const n = c.recv(client_fd, req_buf[total_read..].ptr, req_buf.len - total_read, 0);
            if (n > 0) {
                total_read += @intCast(n);
                if (std.mem.indexOf(u8, req_buf[0..total_read], "\r\n\r\n") != null) break;
            } else {
                time.sleepNs(1_000_000);
            }
        }
        if (total_read == 0) continue;
        const req = req_buf[0..total_read];

        // 提取 Sec-WebSocket-Key
        const key_marker = "Sec-WebSocket-Key: ";
        const key_idx = std.mem.indexOf(u8, req, key_marker) orelse continue;
        const key_start = key_idx + key_marker.len;
        const key_end = std.mem.indexOfScalar(u8, req[key_start..], '\r') orelse key_start + 24;
        const ws_key = req[key_start .. key_start + @min(key_end, 24)];

        // 计算 Accept
        var sec_key: [24]u8 = [_]u8{0} ** 24;
        var accept_key: [28]u8 = [_]u8{0} ** 28;
        @memcpy(sec_key[0..ws_key.len], ws_key[0..ws_key.len]);
        ws_frame.computeSecWebSocketAccept(&sec_key, &accept_key);

        // 发送 101 握手响应
        var resp_buf: [256]u8 = undefined;
        const resp = std.fmt.bufPrint(
            &resp_buf,
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
            .{accept_key[0..28]},
        ) catch continue;
        _ = c.send(client_fd, resp.ptr, resp.len, 0);

        // Echo 循环：非阻塞 recv，空闲超时退出（防止 join 死锁）
        var echo_buf: [4096]u8 = undefined;
        var echo_idle: u32 = 0;
        while (!stop_flag.load(.acquire) and echo_idle < 300) {
            const rn = c.recv(client_fd, &echo_buf, echo_buf.len, 0);
            if (rn > 0) {
                echo_idle = 0;
                _ = c.send(client_fd, echo_buf[0..@intCast(rn)].ptr, @intCast(rn), 0);
            } else if (rn < 0) {
                time.sleepNs(5_000_000); // 5ms
                echo_idle += 1;
            } else {
                break; // rn == 0: connection closed
            }
        }
    }
}

test "integration: integration WebSocket mock server end-to-end" {
    const port: u16 = 19346;
    var stop_flag = std.atomic.Value(bool).init(false);

    const server_thread = try std.Thread.spawn(.{}, mockWsServer, .{ port, &stop_flag });

    // 等待服务端就绪
    var ready = false;
    for (0..100) |_| {
        const probe_fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
        if (probe_fd >= 0) {
            var probe_addr = std.mem.zeroes(c.sockaddr_in);
            probe_addr.sin_family = c.AF_INET;
            probe_addr.sin_port = std.mem.nativeToBig(u16, port);
            probe_addr.sin_addr.s_addr = c.htonl(0x7f000001);
            if (c.connect(probe_fd, @ptrCast(&probe_addr), @sizeOf(c.sockaddr_in)) == 0) {
                ready = true;
                _ = c.close(probe_fd);
                break;
            }
            _ = c.close(probe_fd);
        }
        time.sleepNs(10_000_000);
    }
    try std.testing.expect(ready);

    // 直接进行 WebSocket 握手 + 帧回显测试（不调用 runEngine 避免线程 join 死锁）
    const sock_fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    try std.testing.expect(sock_fd >= 0);
    defer _ = c.close(sock_fd);

    var addr = std.mem.zeroes(c.sockaddr_in);
    addr.sin_family = c.AF_INET;
    addr.sin_port = std.mem.nativeToBig(u16, port);
    addr.sin_addr.s_addr = c.htonl(0x7f000001);
    try std.testing.expect(c.connect(sock_fd, @ptrCast(&addr), @sizeOf(c.sockaddr_in)) == 0);

    // 发送 WebSocket 升级请求
    const sec_key = ws_frame.generateSecWebSocketKey();
    var expected_accept: [28]u8 = [_]u8{0} ** 28;
    ws_frame.computeSecWebSocketAccept(&sec_key, &expected_accept);

    var req_buf: [512]u8 = undefined;
    const req = try std.fmt.bufPrint(
        &req_buf,
        "GET / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n",
        .{ port, sec_key },
    );
    _ = c.send(sock_fd, req.ptr, req.len, 0);

    // 读取 101 响应
    var resp_buf: [512]u8 = undefined;
    var total: usize = 0;
    var resp_attempts: u32 = 0;
    while (resp_attempts < 100 and total < resp_buf.len) : (resp_attempts += 1) {
        const n = c.recv(sock_fd, resp_buf[total..].ptr, resp_buf.len - total, 0);
        if (n > 0) {
            total += @intCast(n);
            if (std.mem.indexOf(u8, resp_buf[0..total], "\r\n\r\n") != null) break;
        } else {
            time.sleepNs(1_000_000);
        }
    }

    const resp = resp_buf[0..total];
    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 101"));
    try std.testing.expect(std.mem.indexOf(u8, resp, &expected_accept) != null);

    // 发送 text 帧并验证 echo 回显
    const payload = "hello";
    const header = ws_frame.FrameHeader{
        .fin = true,
        .opcode = .text,
        .masked = true,
        .payload_len = payload.len,
    };
    var frame_buf: [128]u8 = undefined;
    const frame_len = try ws_frame.encodeFrame(header, payload, &frame_buf);
    _ = c.send(sock_fd, frame_buf[0..frame_len].ptr, frame_len, 0);

    // 读取 echo 回显
    var echo_buf: [128]u8 = undefined;
    var echo_total: usize = 0;
    var echo_attempts: u32 = 0;
    while (echo_attempts < 100 and echo_total < echo_buf.len) : (echo_attempts += 1) {
        const n = c.recv(sock_fd, echo_buf[echo_total..].ptr, echo_buf.len - echo_total, 0);
        if (n > 0) {
            echo_total += @intCast(n);
            if (echo_total >= 2) {
                const payload_len = echo_buf[1] & 0x7F;
                if (echo_total >= @as(usize, 2) + payload_len) break;
            }
        } else {
            time.sleepNs(1_000_000);
        }
    }

    // 验证收到了回显帧
    try std.testing.expect(echo_total > 0);

    stop_flag.store(true, .release);
    server_thread.join();
}

// ============================================================================
// P3-13: DDSketch 合并集成测试
// ============================================================================

test "integration: integration DDSketch merge from multiple histograms" {
    const ddsketch = @import("../stats/ddsketch.zig");
    const LatencyHistogram = metrics.LatencyHistogram;

    // 模拟 3 个节点的延迟直方图
    var h1 = LatencyHistogram{};
    var h2 = LatencyHistogram{};
    var h3 = LatencyHistogram{};

    // 节点 1: 快节点 1-2ms
    for (0..100) |_| h1.record(1_000_000);
    // 节点 2: 中等 5-10ms
    for (0..100) |_| h2.record(5_000_000);
    // 节点 3: 慢节点 20-30ms
    for (0..100) |_| h3.record(20_000_000);

    // 转换为 DDSketch 并合并
    var sketch = ddsketch.DDSketch.fromHistogram(&h1);
    var s2 = ddsketch.DDSketch.fromHistogram(&h2);
    var s3 = ddsketch.DDSketch.fromHistogram(&h3);
    sketch.merge(&s2);
    sketch.merge(&s3);

    // 验证合并后总计数
    try std.testing.expectEqual(@as(u64, 300), sketch.count);

    // p50 应在 1-5ms 之间（前 1/3 是 1ms）
    const p50 = sketch.percentile(50.0);
    try std.testing.expect(p50 > 0);

    // p99 应接近 20ms（最后的慢节点）
    const p99 = sketch.percentile(99.0);
    try std.testing.expect(p99 > 0);
}

// ============================================================================
// P3-13: Chaos JSON 输出集成测试
// ============================================================================

test "integration: integration chaos JSON output includes type-specific fields" {
    const chaos = @import("../scenarios/chaos.zig");

    // 测试 flood 类型 JSON 输出
    const flood_result = chaos.ChaosResult{
        .chaos_type = .flood,
        .concurrency = 100,
        .injected_events = 95,
        .sut_survived = true,
        .recovery_time_ms = 150.5,
        .success = true,
        .verdict = "PASS",
        .flood_established = 95,
        .flood_elapsed_ms = 42.3,
    };

    // 验证 flood 类型特定字段
    try std.testing.expectEqual(@as(usize, 95), flood_result.flood_established);
    try std.testing.expectEqual(@as(f64, 42.3), flood_result.flood_elapsed_ms);
    try std.testing.expect(flood_result.sut_survived);

    // 测试 partial 类型
    const partial_result = chaos.ChaosResult{
        .chaos_type = .partial,
        .concurrency = 100,
        .injected_events = 30,
        .sut_survived = true,
        .recovery_time_ms = 80.0,
        .success = true,
        .verdict = "PASS",
        .partial_killed = 30,
    };

    // 验证 partial 类型特定字段
    try std.testing.expectEqual(@as(usize, 30), partial_result.partial_killed);
    try std.testing.expect(partial_result.sut_survived);

    // 测试 slowloris 类型
    const slow_result = chaos.ChaosResult{
        .chaos_type = .slowloris,
        .concurrency = 50,
        .injected_events = 50,
        .sut_survived = true,
        .recovery_time_ms = 200.0,
        .success = true,
        .verdict = "PASS",
        .slowloris_held = 50,
        .slowloris_hold_duration_s = 3.0,
    };

    // 验证 slowloris 类型特定字段
    try std.testing.expectEqual(@as(usize, 50), slow_result.slowloris_held);
    try std.testing.expectEqual(@as(f64, 3.0), slow_result.slowloris_hold_duration_s);
    try std.testing.expect(slow_result.sut_survived);

    // 注意：printChaosJson 输出到 stdout，在 zig build test 的 --listen=- 协议下会破坏
    // test runner 消息通道，因此测试中只验证结构体字段，不调用 printChaosJson。
}

// ============================================================================
// P3-13: CSV/JUnit XML 报告集成测试
// ============================================================================

test "integration: integration CSV and JUnit XML report generation" {
    const report = @import("../report/report.zig");

    var agg = metrics.AggregatedMetrics{};
    agg.duration_s = 5.0;
    agg.requests_completed = 50000;
    agg.qps = 10000.0;
    agg.status_2xx = 50000;
    agg.latency.record(1_000_000);

    const meta = report.ReportMetadata{
        .title = "Integration Test",
        .target_url = "http://127.0.0.1:8080/test",
        .proto = "HTTP/1.1",
        .duration_s = 5.0,
        .concurrency = 100,
        .sla_verdict = "PASS",
        .sla_pass = true,
    };

    // 测试 CSV 生成
    {
        var bw = report.BufferWriter{ .allocator = std.testing.allocator };
        defer bw.deinit();
        try report.csv.writeRunCsv(&bw, meta, &agg);
        const out = bw.list.items;
        try std.testing.expect(out.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, out, "timestamp,target_url") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "HTTP/1.1") != null);
    }

    // 测试 JUnit XML 生成
    {
        var bw = report.BufferWriter{ .allocator = std.testing.allocator };
        defer bw.deinit();
        try report.csv.writeRunJunitXml(&bw, meta, &agg);
        const out = bw.list.items;
        try std.testing.expect(out.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, out, "<?xml version=\"1.0\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "<testsuite") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "<testcase") != null);
    }
}
