//! HTTP/1 请求 FIFO 与 warmup/measurement epoch 记账。
//!
//! 从 engine/http1.zig 拆出：pipelining 下「一个请求一个 epoch」的配对规则决定指标是否
//! 计入，独立成文件便于审阅守恒式（提交/完成/失败三条路径必须一致）。
const std = @import("std");
const http1 = @import("../http1.zig");
const Http1Conn = http1.Http1Conn;
const metrics = http1.metrics;
const time = http1.time;
const response = @import("response.zig");

/// 是否存在测量窗口内的在途请求（用于区分"空闲连接被服务端回收"与"在途请求失败"）
pub fn hasMeasuredInflight(self: *const Http1Conn) bool {
    var i: usize = 0;
    while (i < self.sample_count) : (i += 1) {
        const s = self.request_samples[(self.sample_head + i) % self.request_samples.len];
        if (s.measured) return true;
    }
    return false;
}

pub fn resetForNewRequest(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) void {
    _ = epoll_fd;
    _ = m;
    self.state = .sending_request;
    self.request_sent = 0;
    self.recv_len = 0;
    self.body_mode = .headers;
    self.body_remaining = 0;
    self.chunk_remaining = 0;
    self.chunk_state = .size;
    self.interim_1xx = false;
    self.no_body = false;
    self.stall_diag_logged = false;
    self.start_time_ns = time.nanoTimestamp();
}

pub fn beginPendingRequest(self: *Http1Conn, m: *metrics.WorkerMetrics) bool {
    if (self.pending_request) return true;
    if (!m.tryAcquireRequest()) return false;
    if (self.awaiting_rate) {
        self.awaiting_rate = false;
        m.awaiting_rate_count -= 1;
        const now = time.nanoTimestamp();
        if (self.await_start_ns != 0 and now > self.await_start_ns) {
            const dur = now - self.await_start_ns;
            self.await_last_ns = dur;
            if (dur > self.await_max_ns) self.await_max_ns = dur;
        }
        self.await_start_ns = 0;
    }
    self.pending_request = true;
    self.pending_start_ns = time.nanoTimestamp();
    self.pending_sched_ns = m.last_acquired_sched_ns;
    self.pending_measured = m.isMeasurementOpenAt(self.pending_start_ns);
    return true;
}

pub fn commitPendingRequest(self: *Http1Conn, m: *metrics.WorkerMetrics) void {
    std.debug.assert(self.pending_request);
    std.debug.assert(self.sample_count < self.request_samples.len);
    const now = time.nanoTimestamp();
    const measured = self.pending_measured and (m.measurement_end_ns == 0 or now < m.measurement_end_ns);
    const tail = (self.sample_head + self.sample_count) % self.request_samples.len;
    self.request_samples[tail] = .{
        .start_ns = self.pending_start_ns,
        .sched_ns = self.pending_sched_ns,
        .measured = measured,
    };
    self.sample_count += 1;
    self.in_flight += 1;
    self.last_activity_ns = now;
    if (measured) m.recordRequestSent(now, self.pending_sched_ns);
    self.pending_request = false;
    self.pending_measured = false;
    self.pending_start_ns = 0;
    self.pending_sched_ns = 0;
    self.request_sent = 0;
}

pub fn commitResponseSample(self: *Http1Conn, m: *metrics.WorkerMetrics, status: u16, now: u64) !void {
    if (self.sample_count == 0) return error.ResponseWithoutRequest;
    const sample = self.request_samples[self.sample_head];
    self.sample_head = (self.sample_head + 1) % self.request_samples.len;
    self.sample_count -= 1;
    self.in_flight -|= 1;
    if (!sample.measured) return;
    const latency_ns = now - sample.start_ns;
    const latency_co_ns = if (sample.sched_ns > 0 and now >= sample.sched_ns) now - sample.sched_ns else latency_ns;
    if (status >= 100 and status <= 599) {
        m.recordCompletionAtWithCo(status, latency_ns, latency_co_ns, now);
    } else {
        m.recordFailureAtWithCo(latency_ns, latency_co_ns, now);
    }
}

test "session: H1 FIFO keeps warmup and measurement epochs through pipelining" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 3);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    conn.metrics_ptr = &m;
    conn.pending_request = true;
    conn.pending_start_ns = 100;
    conn.pending_measured = false;
    commitPendingRequest(&conn, &m);
    m.measurement_active = true;
    conn.pending_request = true;
    conn.pending_start_ns = 200;
    conn.pending_measured = true;
    commitPendingRequest(&conn, &m);
    conn.pending_request = true;
    conn.pending_start_ns = 300;
    conn.pending_measured = true;
    commitPendingRequest(&conn, &m);

    try std.testing.expectEqual(@as(u64, 2), m.requests_sent);
    try std.testing.expectEqual(@as(usize, 3), conn.sample_count);
    try commitResponseSample(&conn, &m, 200, 400);
    try commitResponseSample(&conn, &m, 500, 500);
    try std.testing.expectEqual(@as(u64, 1), m.requests_completed);
    try std.testing.expectEqual(@as(u64, 1), m.status_5xx);
    try std.testing.expectEqual(@as(u64, 1), m.latency.count);
    try std.testing.expectEqual(@as(u64, 0), m.failure_latency.count);
    try commitResponseSample(&conn, &m, 204, 600);
    try std.testing.expectEqual(@as(u64, 2), m.requests_completed);
    try std.testing.expectEqual(@as(u64, 2), m.latency.count);
    try std.testing.expectEqual(@as(usize, 0), conn.sample_count);
}

test "session: H1 partial write retry preserves one token and request epoch" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 2);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{ .measurement_active = true, .rate_limit_per_worker = 1, .rate_tokens = 1 };
    try std.testing.expect(beginPendingRequest(&conn, &m));
    const tokens_after_first_acquire = m.rate_tokens;
    conn.request_sent = 7;
    m.measurement_active = false;
    try std.testing.expect(beginPendingRequest(&conn, &m));
    try std.testing.expectEqual(tokens_after_first_acquire, m.rate_tokens);
    try std.testing.expect(conn.pending_measured);
    conn.last_activity_ns = 1;
    commitPendingRequest(&conn, &m);
    try std.testing.expectEqual(@as(u64, 1), m.requests_sent);
    try std.testing.expect(conn.last_activity_ns > 1);
    try std.testing.expectEqual(@as(usize, 1), conn.sample_count);
    try std.testing.expect(conn.request_samples[conn.sample_head].measured);
}

test "session: H1 cleanup fails only sent measurement requests and clears FIFO" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 3);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    conn.metrics_ptr = &m;
    conn.pending_request = true;
    conn.pending_start_ns = 10;
    conn.pending_measured = false;
    commitPendingRequest(&conn, &m);
    conn.pending_request = true;
    conn.pending_start_ns = 20;
    conn.pending_measured = true;
    commitPendingRequest(&conn, &m);
    conn.pending_request = true;
    conn.pending_start_ns = 30;
    conn.pending_measured = true;
    commitPendingRequest(&conn, &m);

    conn.cleanup(-1);
    try std.testing.expectEqual(@as(u64, 2), m.requests_failed);
    try std.testing.expectEqual(@as(u64, 2), m.failure_latency.count);
    try std.testing.expectEqual(@as(usize, 0), conn.sample_count);
    conn.cleanup(-1);
    try std.testing.expectEqual(@as(u64, 2), m.requests_failed);
}
