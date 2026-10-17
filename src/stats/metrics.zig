const std = @import("std");
const time = @import("time.zig");

/// 纳秒级高精度延迟直方图与基准指标统计器
/// 采用对数分级桶，范围覆盖 1μs 至 60s，内存占用固定，热路径无锁零堆分配。
pub const LatencyHistogram = struct {
    // 桶配置：0~1000us (每10us一桶, 100桶), 1ms~100ms (每1ms一桶, 100桶), 100ms~10s (每50ms一桶, 200桶), >10s (100桶)
    // 采用更通用且连续的对数/分段线性桶：
    // Bucket 0: < 100us
    // Buckets 1..100: 100us ~ 10ms (步长 100us)
    // Buckets 101..300: 10ms ~ 1000ms (步长 5ms)
    // Buckets 301..500: 1s ~ 30s (步长 150ms)
    // Bucket 501: >= 30s
    pub const BUCKET_COUNT = 512;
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
        for (0..BUCKET_COUNT) |i| {
            self.buckets[i] += other.buckets[i];
        }
    }

    fn bucketIndex(self: *const LatencyHistogram, ns: u64) usize {
        _ = self;
        const us = ns / 1_000;
        if (us < 100) {
            return 0;
        } else if (us < 10_000) {
            // 100us ~ 10,000us (10ms) -> 100 桶 (每 100us 一桶)
            const idx = 1 + (us - 100) / 100;
            return @min(idx, 100);
        } else if (us < 1_000_000) {
            // 10ms ~ 1,000ms (1s) -> 198 桶 (每 5ms 一桶)
            const ms = us / 1_000;
            const idx = 101 + (ms - 10) / 5;
            return @min(idx, 300);
        } else if (us < 30_000_000) {
            // 1s ~ 30s -> 200 桶 (每 150ms 一桶)
            const ms = us / 1_000;
            const idx = 301 + (ms - 1_000) / 150;
            return @min(idx, 500);
        } else {
            return BUCKET_COUNT - 1;
        }
    }

    fn valueFromBucketIndex(idx: usize) u64 {
        if (idx == 0) return 50_000; // 50us
        if (idx <= 100) {
            return (100 + (idx - 1) * 100) * 1_000;
        }
        if (idx <= 300) {
            return (10 + (idx - 101) * 5) * 1_000_000;
        }
        if (idx <= 500) {
            return (1_000 + (idx - 301) * 150) * 1_000_000;
        }
        return 30_000_000_000;
    }

    /// 获取特定百分位延迟（如 50.0, 90.0, 99.0, 99.9）单位为纳秒
    pub fn percentile(self: *const LatencyHistogram, p: f64) u64 {
        if (self.count == 0) return 0;
        const target = @as(u64, @intFromFloat(@ceil(@as(f64, @floatFromInt(self.count)) * (p / 100.0))));
        var acc: u64 = 0;
        for (0..BUCKET_COUNT) |i| {
            acc += self.buckets[i];
            if (acc >= target) {
                return valueFromBucketIndex(i);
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

    handshake_time_ns_sum: u128 = 0,
    handshake_count: u64 = 0,

    latency: LatencyHistogram = .{},

    // 令牌桶限速（Worker 私有，无需锁）。rate_limit_per_worker == 0 表示不限速。
    rate_limit_per_worker: f64 = 0,
    rate_tokens: f64 = 0,
    rate_last_ns: u64 = 0,
    // 处于"等待令牌"状态的连接数，供 Worker 空闲时主动 retry
    awaiting_rate_count: u64 = 0,

    /// 补充令牌桶（按自上次调用以来的墙钟时间线性补充，1s 突发上限）
    pub fn refillRateTokens(self: *WorkerMetrics) void {
        if (self.rate_limit_per_worker == 0) return;
        const now = time.nanoTimestamp();
        if (self.rate_last_ns == 0) {
            self.rate_last_ns = now;
            return;
        }
        if (now <= self.rate_last_ns) return;
        const elapsed_s = @as(f64, @floatFromInt(now - self.rate_last_ns)) / 1_000_000_000.0;
        self.rate_tokens += elapsed_s * self.rate_limit_per_worker;
        const burst = self.rate_limit_per_worker;
        if (self.rate_tokens > burst) self.rate_tokens = burst;
        self.rate_last_ns = now;
    }

    /// 尝试获取 1 个请求令牌；成功返回 true 并扣减。不限速时恒为 true。
    pub fn tryAcquireRequest(self: *WorkerMetrics) bool {
        if (self.rate_limit_per_worker == 0) return true;
        self.refillRateTokens();
        if (self.rate_tokens >= 1.0) {
            self.rate_tokens -= 1.0;
            return true;
        }
        return false;
    }

    /// 重置所有度量（用于 warmup 结束后清零再正式计时）。保留限速配置。
    pub fn resetForWarmup(self: *WorkerMetrics) void {
        self.requests_sent = 0;
        self.requests_completed = 0;
        self.status_2xx = 0;
        self.status_3xx = 0;
        self.status_4xx = 0;
        self.status_5xx = 0;
        self.status_other = 0;
        self.errors_connect = 0;
        self.errors_timeout = 0;
        self.errors_read_write = 0;
        self.bytes_received = 0;
        self.bytes_sent = 0;
        self.handshake_time_ns_sum = 0;
        self.handshake_count = 0;
        self.latency = .{};
        // 给满突发令牌，避免 warmup 后首请求被卡一拍
        self.rate_tokens = self.rate_limit_per_worker;
        self.rate_last_ns = 0;
    }

    pub fn recordCompletion(self: *WorkerMetrics, status: u16, latency_ns: u64) void {
        self.requests_completed += 1;
        self.latency.record(latency_ns);

        if (status >= 200 and status < 300) {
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

    pub fn recordHandshake(self: *WorkerMetrics, handshake_ns: u64) void {
        self.handshake_count += 1;
        self.handshake_time_ns_sum += handshake_ns;
    }

    pub fn totalErrors(self: *const WorkerMetrics) u64 {
        return self.errors_connect + self.errors_timeout + self.errors_read_write;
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

    pub fn aggregate(workers: []const WorkerMetrics, duration_s: f64, concurrency: usize, streams: usize) AggregatedMetrics {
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
            agg.status_2xx += w.status_2xx;
            agg.status_3xx += w.status_3xx;
            agg.status_4xx += w.status_4xx;
            agg.status_5xx += w.status_5xx;
            agg.status_other += w.status_other;

            agg.errors_connect += w.errors_connect;
            agg.errors_timeout += w.errors_timeout;
            agg.errors_read_write += w.errors_read_write;

            agg.bytes_received += w.bytes_received;
            agg.bytes_sent += w.bytes_sent;

            agg.handshake_count += w.handshake_count;
            hs_sum += w.handshake_time_ns_sum;

            agg.latency.merge(&w.latency);
        }

        if (duration_s > 0.0) {
            agg.qps = @as(f64, @floatFromInt(agg.requests_completed)) / duration_s;
            agg.throughput_mb_s = (@as(f64, @floatFromInt(agg.bytes_received)) / (1024.0 * 1024.0)) / duration_s;
        }

        if (agg.handshake_count > 0) {
            agg.handshake_avg_ms = (@as(f64, @floatFromInt(hs_sum)) / @as(f64, @floatFromInt(agg.handshake_count))) / 1_000_000.0;
        }

        return agg;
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

        var json_buf: [2048]u8 = undefined;
        const json_slice = std.fmt.bufPrint(
            &json_buf,
            \\{{
            \\  "threads": {d},
            \\  "connections": {d},
            \\  "streams_per_conn": {d},
            \\  "duration_s": {d:.2},
            \\  "requests_sent": {d},
            \\  "requests_completed": {d},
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
            \\  }}
            \\}}
            \\
        , .{
            self.total_workers,
            self.concurrency,
            self.streams_per_conn,
            self.duration_s,
            self.requests_sent,
            self.requests_completed,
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
        }) catch return;

        _ = std.c.write(1, json_slice.ptr, json_slice.len);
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
