//! 单 worker 线程私有指标与 H3 待发计数。
const std = @import("std");
const time = @import("time.zig");
const metrics_types = @import("metrics_types.zig");

const LatencyHistogram = metrics_types.LatencyHistogram;

/// 单 Worker 线程私有指标（无需锁）
pub const H3Pending = struct {
    sampled_workers: u64 = 0,
    first_packet_unsent: u64 = 0,
    udp_pending_packets: u64 = 0,
    awaiting_response: u64 = 0,
    response_started: u64 = 0,
    oldest_request_age_ns: u64 = 0,

    pub fn merge(self: *H3Pending, other: H3Pending) void {
        self.sampled_workers += other.sampled_workers;
        self.first_packet_unsent += other.first_packet_unsent;
        self.udp_pending_packets += other.udp_pending_packets;
        self.awaiting_response += other.awaiting_response;
        self.response_started += other.response_started;
        self.oldest_request_age_ns = @max(self.oldest_request_age_ns, other.oldest_request_age_ns);
    }
};

pub const H3FailureReason = enum { timeout, connection_closed, stream_closed, response_protocol, quic_protocol };

pub const H3DrainFailures = struct {
    timeout: u64 = 0,
    connection_closed: u64 = 0,
    stream_closed: u64 = 0,
    response_protocol: u64 = 0,
    quic_protocol: u64 = 0,
    awaiting_response: u64 = 0,
    response_started: u64 = 0,

    fn record(self: *H3DrainFailures, reason: H3FailureReason, response_started: bool) void {
        switch (reason) {
            inline else => |tag| @field(self, @tagName(tag)) += 1,
        }
        if (response_started) self.response_started += 1 else self.awaiting_response += 1;
    }

    fn merge(self: *H3DrainFailures, other: H3DrainFailures) void {
        inline for (std.meta.fields(H3DrainFailures)) |field| {
            @field(self, field.name) += @field(other, field.name);
        }
    }
};

pub const h3_udp_batch_capacity = 16;

pub const H3UdpBatches = struct {
    send_calls: u64 = 0,
    send_attempted_datagrams: u64 = 0,
    send_partial_calls: u64 = 0,
    send_eagain_calls: u64 = 0,
    send_eintr_calls: u64 = 0,
    send_error_calls: u64 = 0,
    send_retry_calls: u64 = 0,
    recv_calls: u64 = 0,
    recv_datagrams: u64 = 0,
    recv_eagain_calls: u64 = 0,
    recv_error_calls: u64 = 0,
    send_batch_sizes: [h3_udp_batch_capacity]u64 = @splat(0),
    recv_batch_sizes: [h3_udp_batch_capacity]u64 = @splat(0),

    fn merge(self: *H3UdpBatches, other: H3UdpBatches) void {
        inline for (std.meta.fields(H3UdpBatches)) |field| {
            const dst = &@field(self, field.name);
            const src = @field(other, field.name);
            if (field.type == u64) {
                dst.* += src;
            } else {
                for (dst, src) |*count, n| count.* += n;
            }
        }
    }
};

pub const GeneratorMetrics = struct {
    binary_sha256: ?[64]u8 = null,
    available_cpu_count: ?usize = null,
    cpu_sampled_workers: u64 = 0,
    worker_cpu_sum_ns: u64 = 0,
    worker_cpu_max_pct: f64 = 0,
    busiest_worker_id: ?usize = null,
    busiest_worker_window_s: f64 = 0,
    dispatch_lag_max_ns: u64 = 0,
    h3_connections_scanned: u64 = 0,
    h3_connections_driven: u64 = 0,
    h3_scan_productive: u64 = 0,
    h3_scan_no_udp: u64 = 0,
    h3_udp_datagrams_sent: u64 = 0,
    h3_udp_batches: H3UdpBatches = .{},
    h3_drain_failures: H3DrainFailures = .{},
    h3_at_cutoff: H3Pending = .{},
    h3_at_stop: H3Pending = .{},

    pub fn merge(self: *GeneratorMetrics, other: GeneratorMetrics) void {
        self.cpu_sampled_workers += other.cpu_sampled_workers;
        self.worker_cpu_sum_ns += other.worker_cpu_sum_ns;
        if (other.busiest_worker_id != null and
            (self.busiest_worker_id == null or other.worker_cpu_max_pct > self.worker_cpu_max_pct))
        {
            self.worker_cpu_max_pct = other.worker_cpu_max_pct;
            self.busiest_worker_id = other.busiest_worker_id;
            self.busiest_worker_window_s = other.busiest_worker_window_s;
        }
        self.dispatch_lag_max_ns = @max(self.dispatch_lag_max_ns, other.dispatch_lag_max_ns);
        self.h3_connections_scanned += other.h3_connections_scanned;
        self.h3_connections_driven += other.h3_connections_driven;
        self.h3_scan_productive += other.h3_scan_productive;
        self.h3_scan_no_udp += other.h3_scan_no_udp;
        self.h3_udp_datagrams_sent += other.h3_udp_datagrams_sent;
        self.h3_udp_batches.merge(other.h3_udp_batches);
        self.h3_drain_failures.merge(other.h3_drain_failures);
        self.h3_at_cutoff.merge(other.h3_at_cutoff);
        self.h3_at_stop.merge(other.h3_at_stop);
    }
};

pub const WorkerMetrics = struct {
    generator: GeneratorMetrics = .{},
    requests_sent: u64 = 0,
    requests_completed: u64 = 0,
    requests_failed: u64 = 0,
    requests_aborted_at_stop: u64 = 0,
    requests_drained_completed: u64 = 0,
    requests_drained_failed: u64 = 0,
    requests_drained_non_2xx: u64 = 0,
    status_2xx: u64 = 0,
    status_3xx: u64 = 0,
    status_4xx: u64 = 0,
    status_5xx: u64 = 0,
    status_other: u64 = 0,

    errors_connect: u64 = 0,
    errors_timeout: u64 = 0,
    errors_read_write: u64 = 0,
    warmup_errors_connect: u64 = 0,
    warmup_errors_timeout: u64 = 0,
    warmup_errors_read_write: u64 = 0,
    warmup_bytes_received: u64 = 0,
    warmup_bytes_sent: u64 = 0,
    warmup_handshake_count: u64 = 0,
    warmup_handshake_time_ns_sum: u128 = 0,

    bytes_received: u64 = 0,
    bytes_sent: u64 = 0,

    handshake_time_ns_sum: u128 = 0,
    handshake_count: u64 = 0,

    latency: LatencyHistogram = .{},
    latency_co: LatencyHistogram = .{},
    failure_latency: LatencyHistogram = .{},

    // 令牌桶限速（Worker 私有，无需锁）。rate_limit_per_worker == 0 表示不限速。
    rate_limit_per_worker: f64 = 0,
    rate_refill_slack: f64 = 0,
    rate_tokens: f64 = 0,
    rate_last_ns: u64 = 0,
    rate_expected_emit_ns: u64 = 0,
    last_acquired_sched_ns: u64 = 0,
    measurement_active: bool = false,
    measurement_start_ns: u64 = 0,
    measurement_end_ns: u64 = 0,
    // 处于"等待令牌"状态的连接数，供 Worker 空闲时主动 retry
    awaiting_rate_count: u64 = 0,

    /// 补充令牌桶（按单调时钟线性补充，突发容量见 rateBurstCapacity）。
    pub fn refillRateTokens(self: *WorkerMetrics) void {
        self.refillRateTokensAt(time.nanoTimestamp());
    }

    pub fn refillRateTokensAt(self: *WorkerMetrics, now: u64) void {
        if (self.rate_limit_per_worker == 0) return;
        if (self.rate_last_ns == 0) {
            self.rate_last_ns = now;
            return;
        }
        if (now <= self.rate_last_ns) return;
        const elapsed_s = @as(f64, @floatFromInt(now - self.rate_last_ns)) / 1_000_000_000.0;
        self.rate_tokens += elapsed_s * self.rate_limit_per_worker;
        // 突发上限取 10ms 配额（至少 1 个请求）。把上限固定为「1 个请求」会让
        // 高速率场景每轮事件循环只能派发 1 个请求，实测严重欠发且延迟分布失真。
        const burst = self.rateBurstCapacity();
        if (self.rate_tokens > burst) self.rate_tokens = burst;
        self.rate_last_ns = now;
    }

    pub fn nextRateTokenNs(self: *const WorkerMetrics, now: u64) u64 {
        if (self.rate_limit_per_worker == 0 or self.rate_tokens >= 1.0) return now;
        const base = if (self.rate_last_ns == 0) now else self.rate_last_ns;
        const wait_ns: u64 = @intFromFloat(@ceil((1.0 - self.rate_tokens) * 1_000_000_000.0 / self.rate_limit_per_worker));
        return @max(now, base +| wait_ns);
    }

    /// 尝试获取 1 个请求令牌；成功返回 true 并扣减。不限速时恒为 true。
    pub fn tryAcquireRequest(self: *WorkerMetrics) bool {
        return self.tryAcquireRequestAt(time.nanoTimestamp());
    }

    pub fn tryAcquireRequestAt(self: *WorkerMetrics, now: u64) bool {
        if (self.rate_limit_per_worker == 0) {
            self.last_acquired_sched_ns = now;
            return true;
        }
        self.refillRateTokensAt(now);
        if (self.rate_tokens >= 1.0) {
            self.rate_tokens -= 1.0;
            const interval_ns = @as(u64, @intFromFloat(1_000_000_000.0 / self.rate_limit_per_worker));
            if (self.rate_expected_emit_ns == 0 or self.rate_expected_emit_ns + 1_000_000_000 < now) {
                self.rate_expected_emit_ns = now;
            }
            self.last_acquired_sched_ns = self.rate_expected_emit_ns;
            self.rate_expected_emit_ns += interval_ns;
            return true;
        }
        return false;
    }

    /// 退还令牌（连接不可用导致派发失败时调用）。
    /// 同时回退 `rate_expected_emit_ns`，否则每次退还都会让调度时钟继续前移，
    /// 长时间运行后实际速率持续低于设定值（越欠越多）。
    pub fn refundRequestTokens(self: *WorkerMetrics, count: usize) void {
        if (self.rate_limit_per_worker == 0) return;
        const burst = self.rateBurstCapacity();
        self.rate_tokens = @min(burst, self.rate_tokens + @as(f64, @floatFromInt(count)));
        const interval_ns = @as(u64, @intFromFloat(1_000_000_000.0 / self.rate_limit_per_worker));
        const back = interval_ns *| @as(u64, @intCast(count));
        self.rate_expected_emit_ns -|= back;
    }

    /// 令牌桶突发容量为 10ms 配额，低速时保留少量不足一个令牌的唤醒余量。
    fn rateBurstCapacity(self: *const WorkerMetrics) f64 {
        return @max(1.0, self.rate_limit_per_worker * 0.01) + self.rate_refill_slack;
    }

    pub fn recordRequestSent(self: *WorkerMetrics, dispatch_ns: u64, sched_ns: u64) void {
        self.requests_sent += 1;
        if (self.rate_limit_per_worker > 0 and sched_ns != 0) {
            self.generator.dispatch_lag_max_ns = @max(self.generator.dispatch_lag_max_ns, dispatch_ns -| sched_ns);
        }
    }

    pub fn recordCompletion(self: *WorkerMetrics, status: u16, latency_ns: u64) void {
        self.requests_completed += 1;
        self.latency.record(latency_ns);

        if ((status >= 200 and status < 300) or status == 101) {
            self.status_2xx += 1;
        } else if (status >= 300 and status < 400) {
            self.status_3xx += 1;
        } else if (status >= 400 and status < 500) {
            self.status_4xx += 1;
        } else if (status >= 500 and status < 600) {
            self.status_5xx += 1;
        } else {
            self.status_other += 1;
        }
    }

    pub fn recordCompletionAt(self: *WorkerMetrics, status: u16, latency_ns: u64, terminal_ns: u64) void {
        self.recordCompletionAtWithCo(status, latency_ns, latency_ns, terminal_ns);
    }

    pub fn recordCompletionAtWithCo(self: *WorkerMetrics, status: u16, latency_ns: u64, latency_co_ns: u64, terminal_ns: u64) void {
        if (self.measurement_end_ns != 0 and terminal_ns >= self.measurement_end_ns) {
            self.requests_drained_completed += 1;
            if (!((status >= 200 and status < 300) or status == 101)) self.requests_drained_non_2xx += 1;
            return;
        }
        self.recordCompletion(status, latency_ns);
        if (self.rate_limit_per_worker > 0) {
            self.latency_co.record(latency_co_ns);
        }
    }

    pub fn recordFailure(self: *WorkerMetrics, latency_ns: u64) void {
        self.requests_failed += 1;
        self.failure_latency.record(latency_ns);
    }

    pub fn recordFailureAt(self: *WorkerMetrics, latency_ns: u64, terminal_ns: u64) void {
        self.recordFailureAtWithCo(latency_ns, latency_ns, terminal_ns);
    }

    pub fn recordH3FailureAt(self: *WorkerMetrics, latency_ns: u64, now: u64, reason: H3FailureReason, response_started: bool) void {
        if (self.measurement_end_ns != 0 and now >= self.measurement_end_ns) {
            self.generator.h3_drain_failures.record(reason, response_started);
        }
        self.recordFailureAt(latency_ns, now);
    }

    pub fn recordFailureAtWithCo(self: *WorkerMetrics, latency_ns: u64, latency_co_ns: u64, terminal_ns: u64) void {
        _ = latency_co_ns;
        if (self.measurement_end_ns != 0 and terminal_ns >= self.measurement_end_ns) {
            self.requests_drained_failed += 1;
            return;
        }
        self.recordFailure(latency_ns);
    }

    pub fn recordHandshake(self: *WorkerMetrics, handshake_ns: u64) void {
        self.handshake_count += 1;
        self.handshake_time_ns_sum += handshake_ns;
    }

    pub fn isMeasurementOpenAt(self: *const WorkerMetrics, now: u64) bool {
        return self.measurement_active and now >= self.measurement_start_ns and
            (self.measurement_end_ns == 0 or now < self.measurement_end_ns);
    }

    pub fn recordHandshakeAt(self: *WorkerMetrics, handshake_ns: u64, now: u64) void {
        if (!self.isMeasurementOpenAt(now)) return;
        self.recordHandshake(handshake_ns);
    }

    pub fn recordBytesSentAt(self: *WorkerMetrics, bytes: u64, now: u64) void {
        if (self.isMeasurementOpenAt(now)) self.bytes_sent += bytes;
    }

    pub fn recordBytesReceivedAt(self: *WorkerMetrics, bytes: u64, now: u64) void {
        if (self.isMeasurementOpenAt(now)) self.bytes_received += bytes;
    }

    fn shouldCountWindowEvent(self: *const WorkerMetrics, now: u64) bool {
        return !self.measurement_active or self.isMeasurementOpenAt(now);
    }

    pub fn recordConnectErrorAt(self: *WorkerMetrics, now: u64) void {
        if (self.shouldCountWindowEvent(now)) self.errors_connect += 1;
    }

    pub fn recordTimeoutErrorAt(self: *WorkerMetrics, now: u64) void {
        if (self.shouldCountWindowEvent(now)) self.errors_timeout += 1;
    }

    pub fn recordReadWriteErrorAt(self: *WorkerMetrics, now: u64) void {
        if (self.shouldCountWindowEvent(now)) self.errors_read_write += 1;
    }

    pub fn totalErrors(self: *const WorkerMetrics) u64 {
        return self.errors_connect + self.errors_timeout + self.errors_read_write;
    }

    pub fn beginMeasurement(self: *WorkerMetrics, start_ns: u64, end_ns: u64) void {
        self.warmup_errors_connect = self.errors_connect;
        self.warmup_errors_timeout = self.errors_timeout;
        self.warmup_errors_read_write = self.errors_read_write;
        self.warmup_bytes_received = self.bytes_received;
        self.warmup_bytes_sent = self.bytes_sent;
        self.warmup_handshake_count = self.handshake_count;
        self.warmup_handshake_time_ns_sum = self.handshake_time_ns_sum;
        self.measurement_start_ns = start_ns;
        self.measurement_end_ns = end_ns;
        self.measurement_active = true;
    }
};
