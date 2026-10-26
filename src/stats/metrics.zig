const std = @import("std");
const time = @import("time.zig");

/// 向 stdout (fd=1) 写入完整字节串。
/// 所有 `--json` 机器可读输出必须走此函数而非 `std.debug.print`（后者写 stderr），
/// 否则 CI/CD 管道用 `2>/dev/null` 或 `>` 重定向时 JSON 会丢失。
pub fn writeStdout(bytes: []const u8) void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = std.c.write(1, bytes[written..].ptr, bytes.len - written);
        if (n <= 0) break;
        written += @intCast(n);
    }
}

/// 格式化并写入 stdout（bufPrint 级别，适合已知上限的小 JSON 片段）
pub fn printStdout(comptime fmt: []const u8, args: anytype) void {
    var buf: [16384]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    writeStdout(s);
}

/// 纳秒级高精度延迟直方图与基准指标统计器
/// 采用对数分级桶，范围覆盖 1μs 至 60s，内存占用固定，热路径无锁零堆分配。
pub const LatencyHistogram = struct {
    // 桶配置：0~1000us (每10us一桶, 100桶), 1ms~100ms (每1ms一桶, 100桶), 100ms~10s (每50ms一桶, 200桶), >10s (100桶)
    // 采用更通用且连续的对数/分段线性桶：
    // Bucket 0: < 100us
    // Buckets 1..100: 100us ~ 10ms (步长 100us, 100 桶)
    // Buckets 101..1090: 10ms ~ 1000ms (步长 1ms, 990 桶，消除 ±5ms 阶梯误差)
    // Buckets 1091..1290: 1s ~ 30s (步长 150ms, 200 桶)
    // Bucket 1291: >= 30s
    pub const BUCKET_COUNT = 1536;
    buckets: [BUCKET_COUNT]u64 = [_]u64{0} ** BUCKET_COUNT,
    min_ns: u64 = std.math.maxInt(u64),
    max_ns: u64 = 0,
    sum_ns: u128 = 0,
    count: u64 = 0,

    pub fn record(self: *LatencyHistogram, latency_ns: u64) void {
        self.count += 1;
        self.sum_ns += latency_ns;
        if (latency_ns < self.min_ns) self.min_ns = latency_ns;
        if (latency_ns > self.max_ns) self.max_ns = latency_ns;

        const idx = self.bucketIndex(latency_ns);
        self.buckets[idx] += 1;
    }

    pub fn merge(self: *LatencyHistogram, other: *const LatencyHistogram) void {
        if (other.count == 0) return;
        self.count += other.count;
        self.sum_ns += other.sum_ns;
        if (other.min_ns < self.min_ns) self.min_ns = other.min_ns;
        if (other.max_ns > self.max_ns) self.max_ns = other.max_ns;
        // P0-3: 跳过空桶——典型压测场景延迟集中在少数桶中（如 100~200 个），
        // 全量 1536 桶遍历在多节点聚合时开销显著。只加非零桶。
        for (0..BUCKET_COUNT) |i| {
            if (other.buckets[i] == 0) continue;
            self.buckets[i] += other.buckets[i];
        }
    }

    pub fn bucketIndex(self: *const LatencyHistogram, ns: u64) usize {
        _ = self;
        const us = ns / 1_000;
        if (us < 100) {
            return 0;
        } else if (us < 10_000) {
            // 100us ~ 10,000us (10ms) -> 100 桶 (每 100us 一桶)
            const idx = 1 + (us - 100) / 100;
            return @min(idx, 100);
        } else if (us < 1_000_000) {
            // 10ms ~ 1,000ms (1s) -> 990 桶 (每 1ms 一桶)
            const ms = us / 1_000;
            const idx = 101 + (ms - 10);
            return @min(idx, 1090);
        } else if (us < 30_000_000) {
            // 1s ~ 30s -> 200 桶 (每 150ms 一桶)
            const ms = us / 1_000;
            const idx = 1091 + (ms - 1_000) / 150;
            return @min(idx, 1290);
        } else {
            return 1291;
        }
    }

    fn valueFromBucketIndex(idx: usize) u64 {
        if (idx == 0) return 50_000; // 50us
        if (idx <= 100) {
            return (100 + (idx - 1) * 100) * 1_000;
        }
        if (idx <= 1090) {
            return (10 + (idx - 101)) * 1_000_000;
        }
        if (idx <= 1290) {
            return (1_000 + (idx - 1091) * 150) * 1_000_000;
        }
        return 30_000_000_000;
    }

    /// 获取特定百分位延迟（如 50.0, 90.0, 99.0, 99.9）单位为纳秒
    /// P3-12: 使用线性插值在相邻桶之间平滑百分位值，消除阶梯误差
    pub fn percentile(self: *const LatencyHistogram, p: f64) u64 {
        if (self.count == 0) return 0;
        const target = @as(u64, @intFromFloat(@ceil(@as(f64, @floatFromInt(self.count)) * (p / 100.0))));
        var acc: u64 = 0;
        for (0..BUCKET_COUNT) |i| {
            const prev_acc = acc;
            acc += self.buckets[i];
            if (acc >= target) {
                // P3-12: 线性插值——在当前桶内按比例插值
                const bucket_count = self.buckets[i];
                if (bucket_count <= 1) {
                    return valueFromBucketIndex(i);
                }
                // 目标在当前桶内的偏移量
                const offset = target - prev_acc;
                if (offset == 0) return valueFromBucketIndex(i);
                // 当前桶和下一个桶的边界值
                const lo = valueFromBucketIndex(i);
                const hi = if (i + 1 < BUCKET_COUNT) valueFromBucketIndex(i + 1) else self.max_ns;
                if (hi <= lo) return lo;
                // 线性插值: lo + (offset / bucket_count) * (hi - lo)
                const frac = @as(f64, @floatFromInt(offset)) / @as(f64, @floatFromInt(bucket_count));
                const range = @as(f64, @floatFromInt(hi - lo));
                const interpolated = @as(f64, @floatFromInt(lo)) + frac * range;
                return @as(u64, @intFromFloat(@min(interpolated, @as(f64, @floatFromInt(self.max_ns)))));
            }
        }
        return self.max_ns;
    }

    pub fn meanNs(self: *const LatencyHistogram) u64 {
        if (self.count == 0) return 0;
        return @as(u64, @intCast(self.sum_ns / self.count));
    }
};

/// 单 Worker 线程私有指标（无需锁）
pub const WorkerMetrics = struct {
    requests_sent: u64 = 0,
    requests_completed: u64 = 0,
    requests_failed: u64 = 0,
    requests_aborted_at_stop: u64 = 0,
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
    rate_tokens: f64 = 0,
    rate_last_ns: u64 = 0,
    rate_expected_emit_ns: u64 = 0,
    last_acquired_sched_ns: u64 = 0,
    measurement_active: bool = false,
    measurement_start_ns: u64 = 0,
    measurement_end_ns: u64 = 0,
    // 处于"等待令牌"状态的连接数，供 Worker 空闲时主动 retry
    awaiting_rate_count: u64 = 0,

    /// 补充令牌桶（按自上次调用以来的墙钟时间线性补充，1s 突发上限）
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
        // One whole request is the smallest useful burst, even when the
        // aggregate rate divided across workers is fractional.
        const burst = @max(1.0, self.rate_limit_per_worker);
        if (self.rate_tokens > burst) self.rate_tokens = burst;
        self.rate_last_ns = now;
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

    pub fn refundRequestTokens(self: *WorkerMetrics, count: usize) void {
        if (self.rate_limit_per_worker == 0) return;
        const burst = @max(1.0, self.rate_limit_per_worker);
        self.rate_tokens = @min(burst, self.rate_tokens + @as(f64, @floatFromInt(count)));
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
            self.requests_aborted_at_stop += 1;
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

    pub fn recordFailureAtWithCo(self: *WorkerMetrics, latency_ns: u64, latency_co_ns: u64, terminal_ns: u64) void {
        _ = latency_co_ns;
        if (self.measurement_end_ns != 0 and terminal_ns >= self.measurement_end_ns) {
            self.requests_aborted_at_stop += 1;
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

/// 聚合所有 Worker 线程后的全局统计报表
pub const AggregatedMetrics = struct {
    total_workers: usize = 0,
    concurrency: usize = 0,
    streams_per_conn: usize = 1,
    duration_s: f64 = 0.0,

    requests_sent: u64 = 0,
    requests_completed: u64 = 0,
    requests_failed: u64 = 0,
    requests_aborted_at_stop: u64 = 0,
    requests_inflight: u64 = 0,
    valid: bool = false,
    validity_reason: []const u8 = "not_evaluated",
    status_2xx: u64 = 0,
    status_3xx: u64 = 0,
    status_4xx: u64 = 0,
    status_5xx: u64 = 0,
    status_other: u64 = 0,

    errors_connect: u64 = 0,
    errors_timeout: u64 = 0,
    errors_read_write: u64 = 0,

    bytes_received: u64 = 0,
    bytes_sent: u64 = 0,

    handshake_count: u64 = 0,
    handshake_avg_ms: f64 = 0.0,

    qps: f64 = 0.0,
    throughput_mb_s: f64 = 0.0,

    latency: LatencyHistogram = .{},
    latency_co: LatencyHistogram = .{},
    failure_latency: LatencyHistogram = .{},

    pub fn aggregate(workers: []const WorkerMetrics, duration_s: f64, concurrency: usize, streams: usize, tolerate_errors: bool) AggregatedMetrics {
        var agg = AggregatedMetrics{
            .total_workers = workers.len,
            .concurrency = concurrency,
            .streams_per_conn = streams,
            .duration_s = duration_s,
        };

        var hs_sum: u128 = 0;
        for (workers) |*w| {
            agg.requests_sent += w.requests_sent;
            agg.requests_completed += w.requests_completed;
            agg.requests_failed += w.requests_failed;
            agg.requests_aborted_at_stop += w.requests_aborted_at_stop;
            agg.status_2xx += w.status_2xx;
            agg.status_3xx += w.status_3xx;
            agg.status_4xx += w.status_4xx;
            agg.status_5xx += w.status_5xx;
            agg.status_other += w.status_other;

            agg.errors_connect += w.errors_connect -| w.warmup_errors_connect;
            agg.errors_timeout += w.errors_timeout -| w.warmup_errors_timeout;
            agg.errors_read_write += w.errors_read_write -| w.warmup_errors_read_write;

            agg.bytes_received += w.bytes_received -| w.warmup_bytes_received;
            agg.bytes_sent += w.bytes_sent -| w.warmup_bytes_sent;

            agg.handshake_count += w.handshake_count -| w.warmup_handshake_count;
            hs_sum += w.handshake_time_ns_sum -| w.warmup_handshake_time_ns_sum;

            agg.latency.merge(&w.latency);
            agg.latency_co.merge(&w.latency_co);
            agg.failure_latency.merge(&w.failure_latency);
        }

        const terminal = agg.requests_completed + agg.requests_failed + agg.requests_aborted_at_stop;
        agg.requests_inflight = if (agg.requests_sent >= terminal) agg.requests_sent - terminal else 0;
        const status_total = agg.status_2xx + agg.status_3xx + agg.status_4xx + agg.status_5xx + agg.status_other;
        agg.validity_reason = agg.computeValidityReason(status_total, terminal, tolerate_errors);
        agg.valid = std.mem.eql(u8, agg.validity_reason, "valid");

        if (duration_s > 0.0) {
            agg.qps = @as(f64, @floatFromInt(agg.requests_completed)) / duration_s;
            agg.throughput_mb_s = (@as(f64, @floatFromInt(agg.bytes_received)) / (1024.0 * 1024.0)) / duration_s;
        }

        if (agg.handshake_count > 0) {
            agg.handshake_avg_ms = (@as(f64, @floatFromInt(hs_sum)) / @as(f64, @floatFromInt(agg.handshake_count))) / 1_000_000.0;
        }

        return agg;
    }

    fn computeValidityReason(self: *const AggregatedMetrics, status_total: u64, terminal: u64, tolerate_errors: bool) []const u8 {
        if (!std.math.isFinite(self.duration_s) or self.duration_s <= 0.0) return "invalid_measurement_window";
        if (self.requests_sent == 0) return "zero_requests_sent";
        if (self.requests_inflight != 0 or self.requests_sent != terminal) return "request_count_not_conserved";
        if (status_total != self.requests_completed) return "response_status_count_mismatch";
        if (self.latency.count != self.requests_completed or self.failure_latency.count != self.requests_failed) return "latency_sample_count_mismatch";
        if (tolerate_errors) return "valid";
        // 严格门禁（默认 fail-closed）：
        if (self.requests_completed == 0 or self.status_2xx == 0) return "no_successful_2xx_response";
        if (self.requests_failed != 0 or self.errors_connect != 0 or self.errors_timeout != 0 or self.errors_read_write != 0) return "request_or_transport_errors";
        if (self.status_3xx != 0 or self.status_4xx != 0 or self.status_5xx != 0 or self.status_other != 0) return "non_2xx_response";
        return "valid";
    }

    /// 终端高保真格式化输出
    pub fn printSummary(self: *const AggregatedMetrics, show_latency: bool) void {
        std.debug.print("\n========================= zlbench Summary =========================\n", .{});
        std.debug.print("Threads:        {d} workers\n", .{self.total_workers});
        std.debug.print("Connections:    {d} conns, {d} streams/conn (Total target in-flight: {d})\n", .{
            self.concurrency,
            self.streams_per_conn,
            self.concurrency * self.streams_per_conn,
        });
        std.debug.print("Duration:       {d:.2} s\n", .{self.duration_s});
        std.debug.print("-------------------------------------------------------------------\n", .{});
        std.debug.print("Requests:       {d} total, {d} completed\n", .{ self.requests_sent, self.requests_completed });
        std.debug.print("Terminal:       failed={d}, aborted_at_stop={d}, inflight={d}, success_2xx={d}\n", .{
            self.requests_failed, self.requests_aborted_at_stop, self.requests_inflight, self.status_2xx,
        });
        std.debug.print("Sample valid:   {s} ({s})\n", .{ if (self.valid) "true" else "false", self.validity_reason });
        std.debug.print("Throughput:     {d:.2} req/sec ({d:.2} MB/s)\n", .{ self.qps, self.throughput_mb_s });
        std.debug.print("Handshake Avg:  {d:.2} ms ({d} handshakes)\n", .{ self.handshake_avg_ms, self.handshake_count });
        std.debug.print("Status Codes:   2xx={d}, 3xx={d}, 4xx={d}, 5xx={d}, other={d}\n", .{
            self.status_2xx,
            self.status_3xx,
            self.status_4xx,
            self.status_5xx,
            self.status_other,
        });
        std.debug.print("Errors:         connect={d}, timeout={d}, read/write={d}\n", .{
            self.errors_connect,
            self.errors_timeout,
            self.errors_read_write,
        });
        std.debug.print("Failed latency: {d} samples\n", .{self.failure_latency.count});
        if (self.failure_latency.count > 0) {
            std.debug.print("  Failed Avg/P50/P99/Max: {d:.3}/{d:.3}/{d:.3}/{d:.3} ms\n", .{
                @as(f64, @floatFromInt(self.failure_latency.meanNs())) / 1_000_000.0,
                @as(f64, @floatFromInt(self.failure_latency.percentile(50.0))) / 1_000_000.0,
                @as(f64, @floatFromInt(self.failure_latency.percentile(99.0))) / 1_000_000.0,
                @as(f64, @floatFromInt(self.failure_latency.max_ns)) / 1_000_000.0,
            });
        }

        if (self.requests_completed > 0) {
            const min_ms = @as(f64, @floatFromInt(self.latency.min_ns)) / 1_000_000.0;
            const p50_ms = @as(f64, @floatFromInt(self.latency.percentile(50.0))) / 1_000_000.0;
            const p75_ms = @as(f64, @floatFromInt(self.latency.percentile(75.0))) / 1_000_000.0;
            const p90_ms = @as(f64, @floatFromInt(self.latency.percentile(90.0))) / 1_000_000.0;
            const p99_ms = @as(f64, @floatFromInt(self.latency.percentile(99.0))) / 1_000_000.0;
            const p999_ms = @as(f64, @floatFromInt(self.latency.percentile(99.9))) / 1_000_000.0;
            const max_ms = @as(f64, @floatFromInt(self.latency.max_ns)) / 1_000_000.0;
            const mean_ms = @as(f64, @floatFromInt(self.latency.meanNs())) / 1_000_000.0;

            std.debug.print("-------------------------------------------------------------------\n", .{});
            std.debug.print("Latency Distribution:\n", .{});
            std.debug.print("  Min:          {d:.3} ms\n", .{min_ms});
            std.debug.print("  Avg:          {d:.3} ms\n", .{mean_ms});
            std.debug.print("  P50:          {d:.3} ms\n", .{p50_ms});
            std.debug.print("  P75:          {d:.3} ms\n", .{p75_ms});
            std.debug.print("  P90:          {d:.3} ms\n", .{p90_ms});
            std.debug.print("  P99:          {d:.3} ms\n", .{p99_ms});
            std.debug.print("  P99.9:        {d:.3} ms\n", .{p999_ms});
            std.debug.print("  Max:          {d:.3} ms\n", .{max_ms});

            if (show_latency) {
                std.debug.print("-------------------------------------------------------------------\n", .{});
                std.debug.print("Detailed Percentiles:\n", .{});
                const percentiles = [_]f64{ 10.0, 25.0, 50.0, 75.0, 90.0, 95.0, 99.0, 99.5, 99.9 };
                for (percentiles) |p| {
                    const lat_ms = @as(f64, @floatFromInt(self.latency.percentile(p))) / 1_000_000.0;
                    std.debug.print("  {d:>5.1}%       {d:>9.3} ms\n", .{ p, lat_ms });
                }
            }

            if (self.latency_co.count > 0) {
                const co_min_ms = @as(f64, @floatFromInt(self.latency_co.min_ns)) / 1_000_000.0;
                const co_p50_ms = @as(f64, @floatFromInt(self.latency_co.percentile(50.0))) / 1_000_000.0;
                const co_p75_ms = @as(f64, @floatFromInt(self.latency_co.percentile(75.0))) / 1_000_000.0;
                const co_p90_ms = @as(f64, @floatFromInt(self.latency_co.percentile(90.0))) / 1_000_000.0;
                const co_p99_ms = @as(f64, @floatFromInt(self.latency_co.percentile(99.0))) / 1_000_000.0;
                const co_p999_ms = @as(f64, @floatFromInt(self.latency_co.percentile(99.9))) / 1_000_000.0;
                const co_max_ms = @as(f64, @floatFromInt(self.latency_co.max_ns)) / 1_000_000.0;
                const co_mean_ms = @as(f64, @floatFromInt(self.latency_co.meanNs())) / 1_000_000.0;

                std.debug.print("-------------------------------------------------------------------\n", .{});
                std.debug.print("Latency Distribution (CO Corrected, wait + service):\n", .{});
                std.debug.print("  Min:          {d:.3} ms\n", .{co_min_ms});
                std.debug.print("  Avg:          {d:.3} ms\n", .{co_mean_ms});
                std.debug.print("  P50:          {d:.3} ms\n", .{co_p50_ms});
                std.debug.print("  P75:          {d:.3} ms\n", .{co_p75_ms});
                std.debug.print("  P90:          {d:.3} ms\n", .{co_p90_ms});
                std.debug.print("  P99:          {d:.3} ms\n", .{co_p99_ms});
                std.debug.print("  P99.9:        {d:.3} ms\n", .{co_p999_ms});
                std.debug.print("  Max:          {d:.3} ms\n", .{co_max_ms});
            }
        }
        std.debug.print("===================================================================\n", .{});
    }

    /// JSON 格式序列化（供自动化压测脚本与报表直接解析，输出至标准输出 STDOUT）
    pub fn printJson(self: *const AggregatedMetrics) void {
        const min_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.min_ns)) / 1_000_000.0 else 0.0;
        const p50_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.percentile(50.0))) / 1_000_000.0 else 0.0;
        const p90_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.percentile(90.0))) / 1_000_000.0 else 0.0;
        const p99_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.percentile(99.0))) / 1_000_000.0 else 0.0;
        const p999_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.percentile(99.9))) / 1_000_000.0 else 0.0;
        const max_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.max_ns)) / 1_000_000.0 else 0.0;
        const mean_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.meanNs())) / 1_000_000.0 else 0.0;

        const co_min_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.min_ns)) / 1_000_000.0 else 0.0;
        const co_p50_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.percentile(50.0))) / 1_000_000.0 else 0.0;
        const co_p90_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.percentile(90.0))) / 1_000_000.0 else 0.0;
        const co_p99_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.percentile(99.0))) / 1_000_000.0 else 0.0;
        const co_p999_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.percentile(99.9))) / 1_000_000.0 else 0.0;
        const co_max_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.max_ns)) / 1_000_000.0 else 0.0;
        const co_mean_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.meanNs())) / 1_000_000.0 else 0.0;

        var json_buf: [8192]u8 = undefined;
        const part1 = std.fmt.bufPrint(&json_buf,
            \\{{
            \\  "threads": {d},
            \\  "connections": {d},
            \\  "streams_per_conn": {d},
            \\  "duration_s": {d:.2},
            \\  "requests_sent": {d},
            \\  "requests_completed": {d},
            \\  "requests_success": {d},
            \\  "requests_failed": {d},
            \\  "requests_aborted_at_stop": {d},
            \\  "requests_inflight": {d},
            \\  "valid": {},
            \\  "validity_reason": "{s}",
            \\  "latency_samples": {d},
            \\  "failed_latency_samples": {d},
            \\  "qps": {d:.2},
            \\  "throughput_mb_s": {d:.2},
            \\  "handshake_avg_ms": {d:.2},
            \\  "status_2xx": {d},
            \\  "status_3xx": {d},
            \\  "status_4xx": {d},
            \\  "status_5xx": {d},
            \\  "status_other": {d},
            \\  "errors_connect": {d},
            \\  "errors_timeout": {d},
            \\  "errors_read_write": {d},
            \\  "latency_ms": {{
            \\    "min": {d:.3},
            \\    "mean": {d:.3},
            \\    "p50": {d:.3},
            \\    "p90": {d:.3},
            \\    "p99": {d:.3},
            \\    "p999": {d:.3},
            \\    "max": {d:.3}
            \\  }},
            \\
        , .{
            self.total_workers,
            self.concurrency,
            self.streams_per_conn,
            self.duration_s,
            self.requests_sent,
            self.requests_completed,
            self.status_2xx,
            self.requests_failed,
            self.requests_aborted_at_stop,
            self.requests_inflight,
            self.valid,
            self.validity_reason,
            self.latency.count,
            self.failure_latency.count,
            self.qps,
            self.throughput_mb_s,
            self.handshake_avg_ms,
            self.status_2xx,
            self.status_3xx,
            self.status_4xx,
            self.status_5xx,
            self.status_other,
            self.errors_connect,
            self.errors_timeout,
            self.errors_read_write,
            min_ms,
            mean_ms,
            p50_ms,
            p90_ms,
            p99_ms,
            p999_ms,
            max_ms,
        }) catch {
            std.debug.print("FATAL: printJson overflow writing part1 (cap 8192B); emitting no JSON — gate must fail-closed.\n", .{});
            return;
        };

        const part2 = std.fmt.bufPrint(json_buf[part1.len..],
            \\  "latency_co_ms": {{
            \\    "min": {d:.3},
            \\    "mean": {d:.3},
            \\    "p50": {d:.3},
            \\    "p90": {d:.3},
            \\    "p99": {d:.3},
            \\    "p999": {d:.3},
            \\    "max": {d:.3}
            \\  }}
            \\}}
            \\
        , .{
            co_min_ms,
            co_mean_ms,
            co_p50_ms,
            co_p90_ms,
            co_p99_ms,
            co_p999_ms,
            co_max_ms,
        }) catch {
            std.debug.print("FATAL: printJson overflow writing part2 (cap 8192B); emitting no JSON — gate must fail-closed.\n", .{});
            return;
        };

        const total_len = part1.len + part2.len;
        _ = std.c.write(1, json_buf[0..total_len].ptr, total_len);
    }
};

test "LatencyHistogram basic records and percentiles" {
    var hist = LatencyHistogram{};
    // 记录 100 个 1ms (1,000,000ns) 的请求
    for (0..100) |_| {
        hist.record(1_000_000);
    }
    // 记录 100 个 10ms (10,000,000ns) 的请求
    for (0..100) |_| {
        hist.record(10_000_000);
    }

    try std.testing.expectEqual(@as(u64, 200), hist.count);
    const p50 = hist.percentile(50.0);
    try std.testing.expect(p50 <= 1_500_000);
    const p90 = hist.percentile(90.0);
    try std.testing.expect(p90 >= 9_000_000);
}

test "LatencyHistogram linear interpolation smooths percentile values" {
    // P3-12: 测试线性插值在相邻桶之间产生更平滑的百分位值
    var hist = LatencyHistogram{};
    // 记录 10 个 5ms (5,000,000ns) 的请求
    for (0..10) |_| {
        hist.record(5_000_000);
    }
    // 记录 10 个 15ms (15,000,000ns) 的请求
    for (0..10) |_| {
        hist.record(15_000_000);
    }
    // P50 应该在前半段（5ms 附近），不能是 0
    const p50 = hist.percentile(50.0);
    try std.testing.expect(p50 > 0);
    // P90 应该在后半段（15ms 附近）
    const p90 = hist.percentile(90.0);
    try std.testing.expect(p90 >= 10_000_000);
    // 插值结果应该比桶代表值更精确
    // 不应该返回 0（空直方图）
    try std.testing.expect(hist.percentile(50.0) > 0);
}

test "LatencyHistogram merge combines two histograms" {
    var hist1 = LatencyHistogram{};
    var hist2 = LatencyHistogram{};
    for (0..50) |_| hist1.record(1_000_000);
    for (0..50) |_| hist2.record(5_000_000);
    hist1.merge(&hist2);
    try std.testing.expectEqual(@as(u64, 100), hist1.count);
    const p50 = hist1.percentile(50.0);
    try std.testing.expect(p50 > 0);
}

test "fractional per-worker rate composes to aggregate rate without startup burst" {
    var workers: [8]WorkerMetrics = undefined;
    for (&workers) |*worker| worker.* = .{};
    for (&workers, 0..) |*worker, i| {
        worker.rate_limit_per_worker = 0.125;
        worker.rate_tokens = @as(f64, @floatFromInt(7 - i)) / 8.0;
        worker.rate_last_ns = 1_000_000_000;
    }
    var dispatched: u64 = 0;
    for (&workers) |*worker| try std.testing.expect(!worker.tryAcquireRequestAt(1_000_000_000));
    for (2..7) |sec| {
        const now = @as(u64, sec) * 1_000_000_000;
        for (&workers) |*worker| {
            if (worker.tryAcquireRequestAt(now)) dispatched += 1;
        }
    }
    try std.testing.expectEqual(@as(u64, 5), dispatched); // R=1/s, W=8, first 5 seconds.
    for (7..12) |sec| {
        const now = @as(u64, sec) * 1_000_000_000;
        for (&workers) |*worker| {
            if (worker.tryAcquireRequestAt(now)) dispatched += 1;
        }
    }
    try std.testing.expectEqual(@as(u64, 10), dispatched);
}

test "sample validity rejects transport errors and request failures" {
    var worker = WorkerMetrics{ .requests_sent = 1, .requests_completed = 1, .status_2xx = 1 };
    worker.latency.record(1_000_000);
    try std.testing.expect(AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false).valid);
    worker.errors_connect = 1;
    try std.testing.expect(!AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false).valid);
    worker.errors_connect = 0;
    worker.requests_failed = 1;
    try std.testing.expect(!AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false).valid);
}

test "sample validity rejects nonpositive or nonfinite measurement windows" {
    const worker = WorkerMetrics{
        .requests_sent = 1,
        .requests_completed = 1,
        .status_2xx = 1,
        .latency = blk: {
            var hist = LatencyHistogram{};
            hist.record(1_000_000);
            break :blk hist;
        },
    };
    try std.testing.expectEqualStrings("invalid_measurement_window", AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 0, 1, 1, false).validity_reason);
    try std.testing.expectEqualStrings("invalid_measurement_window", AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, std.math.nan(f64), 1, 1, false).validity_reason);
}

test "terminals at cutoff are aborted and excluded from response latency" {
    var worker = WorkerMetrics{
        .requests_sent = 2,
        .measurement_active = true,
        .measurement_start_ns = 10,
        .measurement_end_ns = 20,
    };
    worker.recordCompletionAt(200, 9, 19);
    worker.recordCompletionAt(200, 10, 20);
    try std.testing.expectEqual(@as(u64, 1), worker.requests_completed);
    try std.testing.expectEqual(@as(u64, 1), worker.requests_aborted_at_stop);
    try std.testing.expectEqual(@as(u64, 1), worker.latency.count);
    const agg = AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false);
    try std.testing.expect(agg.valid);
    try std.testing.expectEqual(@as(u64, 0), agg.requests_inflight);
}

test "tolerate-errors relaxes gating but keeps conservation" {
    var worker = WorkerMetrics{ .requests_sent = 1, .requests_completed = 1, .status_5xx = 1, .errors_connect = 1 };
    worker.latency.record(1_000_000);
    try std.testing.expect(!AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false).valid);
    try std.testing.expect(AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, true).valid);
    worker.requests_sent = 2;
    try std.testing.expect(!AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, true).valid);
}

test "coordinated omission records wait plus service latency when rate limited" {
    var worker = WorkerMetrics{
        .rate_limit_per_worker = 100.0, // 100 req/sec = 10ms interval
        .rate_tokens = 1.0,
        .rate_last_ns = 100_000_000,
    };
    // Acquire at t = 100ms
    try std.testing.expect(worker.tryAcquireRequestAt(100_000_000));
    // Scheduled emission was 100ms, but actual dispatch happened at 120ms (20ms wait)
    // Response completes at 125ms (5ms service time)
    const completion_ns: u64 = 125_000_000;
    const emit_ns: u64 = 120_000_000;
    const sched_ns = worker.last_acquired_sched_ns;
    const lat_ns = completion_ns - emit_ns; // 5ms
    const lat_co_ns = completion_ns - sched_ns; // 25ms

    worker.recordCompletionAtWithCo(200, lat_ns, lat_co_ns, completion_ns);
    try std.testing.expectEqual(@as(u64, 1), worker.latency.count);
    try std.testing.expectEqual(@as(u64, 1), worker.latency_co.count);
    try std.testing.expectEqual(@as(u64, 5_000_000), worker.latency.min_ns);
    try std.testing.expectEqual(@as(u64, 25_000_000), worker.latency_co.min_ns);

    const agg = AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false);
    try std.testing.expectEqual(@as(u64, 1), agg.latency_co.count);
    try std.testing.expectEqual(@as(u64, 25_000_000), agg.latency_co.min_ns);
}

test "status 101 switching protocols is counted as status_2xx" {
    var worker = WorkerMetrics{};
    worker.recordCompletion(101, 1000);
    try std.testing.expectEqual(@as(u64, 1), worker.status_2xx);
    try std.testing.expectEqual(@as(u64, 0), worker.status_other);
}
