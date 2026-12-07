const std = @import("std");
const stdout_mod = @import("stdout.zig");
const metrics_types = @import("metrics_types.zig");
const metrics_worker = @import("metrics_worker.zig");
const metrics_aggregate = @import("metrics_aggregate.zig");

pub const writeStdout = stdout_mod.writeStdout;
pub const printStdout = stdout_mod.printStdout;

pub const RequestOutcomes = metrics_types.RequestOutcomes;
pub const LatencyHistogram = metrics_types.LatencyHistogram;
pub const HistogramSnapshot = metrics_types.HistogramSnapshot;

pub const H3Pending = metrics_worker.H3Pending;
pub const H3FailureReason = metrics_worker.H3FailureReason;
pub const H3DrainFailures = metrics_worker.H3DrainFailures;
pub const h3_udp_batch_capacity = metrics_worker.h3_udp_batch_capacity;
pub const H3UdpBatches = metrics_worker.H3UdpBatches;
pub const GeneratorMetrics = metrics_worker.GeneratorMetrics;
pub const WorkerMetrics = metrics_worker.WorkerMetrics;

pub const PerNodeMetric = metrics_aggregate.PerNodeMetric;
pub const AggregatedMetrics = metrics_aggregate.AggregatedMetrics;

const quoteJsonField = metrics_aggregate.quoteJsonField;

test "metrics: LatencyHistogram basic records and percentiles" {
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

test "metrics: LatencyHistogram linear interpolation smooths percentile values" {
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

test "metrics: LatencyHistogram merge combines two histograms" {
    var hist1 = LatencyHistogram{};
    var hist2 = LatencyHistogram{};
    for (0..50) |_| hist1.record(1_000_000);
    for (0..50) |_| hist2.record(5_000_000);
    hist1.merge(&hist2);
    try std.testing.expectEqual(@as(u64, 100), hist1.count);
    const p50 = hist1.percentile(50.0);
    try std.testing.expect(p50 > 0);
}

test "metrics: fractional per-worker rate composes to aggregate rate without startup burst" {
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

test "metrics: sample validity rejects transport errors and request failures" {
    var worker = WorkerMetrics{ .requests_sent = 1, .requests_completed = 1, .status_2xx = 1 };
    worker.latency.record(1_000_000);
    try std.testing.expect(AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false).valid);
    worker.errors_connect = 1;
    try std.testing.expect(!AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false).valid);
    worker.errors_connect = 0;
    worker.requests_failed = 1;
    try std.testing.expect(!AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false).valid);
}

test "metrics: sample validity rejects nonpositive or nonfinite measurement windows" {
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

test "metrics: terminals in drain are conserved and excluded from measurement latency" {
    var worker = WorkerMetrics{
        .requests_sent = 2,
        .measurement_active = true,
        .measurement_start_ns = 10,
        .measurement_end_ns = 20,
    };
    worker.recordCompletionAt(200, 9, 19);
    worker.recordCompletionAt(200, 10, 20);
    try std.testing.expectEqual(@as(u64, 1), worker.requests_completed);
    try std.testing.expectEqual(@as(u64, 1), worker.requests_drained_completed);
    try std.testing.expectEqual(@as(u64, 0), worker.requests_aborted_at_stop);
    try std.testing.expectEqual(@as(u64, 1), worker.latency.count);
    const agg = AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false);
    try std.testing.expect(agg.valid);
    try std.testing.expectEqual(@as(u64, 0), agg.requests_inflight);
    worker.recordFailureAt(5, 21);
    worker.requests_sent += 1;
    const failed_drain = AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false);
    try std.testing.expectEqual(@as(u64, 1), failed_drain.requests_drained_failed);
    try std.testing.expectEqualStrings("request_or_transport_errors", failed_drain.validity_reason);
    worker.recordCompletionAt(500, 5, 22);
    worker.requests_sent += 1;
    const non_2xx_drain = AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false);
    try std.testing.expectEqual(@as(u64, 1), non_2xx_drain.requests_drained_non_2xx);
    try std.testing.expectEqual(@as(u64, 2), non_2xx_drain.requests_drained_completed);
    worker.requests_drained_failed = 0;
    worker.requests_sent -= 1;
    try std.testing.expectEqualStrings("non_2xx_response", AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false).validity_reason);
    worker.requests_aborted_at_stop += 1;
    worker.requests_sent += 1;
    try std.testing.expectEqualStrings("drain_incomplete", AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, true).validity_reason);
}

test "metrics: tolerate-errors relaxes gating but keeps conservation" {
    var worker = WorkerMetrics{ .requests_sent = 1, .requests_completed = 1, .status_5xx = 1, .errors_connect = 1 };
    worker.latency.record(1_000_000);
    try std.testing.expect(!AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, false).valid);
    try std.testing.expect(AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, true).valid);
    worker.requests_sent = 2;
    try std.testing.expect(!AggregatedMetrics.aggregate(&[_]WorkerMetrics{worker}, 1, 1, 1, true).valid);
}

test "metrics: next request token follows the stored refill epoch" {
    const ms = std.time.ns_per_ms;
    var m = WorkerMetrics{ .rate_limit_per_worker = 200, .rate_tokens = 0.5, .rate_last_ns = 100 * ms };
    const deadline = 102 * ms + ms / 2;
    try std.testing.expectEqual(deadline, m.nextRateTokenNs(101 * ms));
    try std.testing.expectEqual(deadline + ms, m.nextRateTokenNs(deadline + ms));
    try std.testing.expect(m.tryAcquireRequestAt(deadline));
    try std.testing.expectEqual(deadline + 5 * ms, m.nextRateTokenNs(deadline));
}

test "metrics: low rate refills preserve bounded fractional wakeup credit" {
    const ms = std.time.ns_per_ms;
    const epoch = 100 * ms;
    var m = WorkerMetrics{ .rate_limit_per_worker = 17, .rate_refill_slack = 17 * 0.002, .rate_last_ns = epoch };
    var now: u64 = epoch;
    for (1..101) |i| {
        const due = m.nextRateTokenNs(now);
        now = ((due + ms - 1) / ms) * ms + ms / 4;
        try std.testing.expect(m.tryAcquireRequestAt(now));
        const target = epoch + @as(u64, i) * std.time.ns_per_s / 17;
        try std.testing.expect(now >= target);
        try std.testing.expect(now - target < 2 * ms);
        try std.testing.expect(!m.tryAcquireRequestAt(now));
    }
    now += 10 * std.time.ns_per_s;
    try std.testing.expect(m.tryAcquireRequestAt(now));
    try std.testing.expect(!m.tryAcquireRequestAt(now));
}

test "metrics: coordinated omission records wait plus service latency when rate limited" {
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

test "metrics: status 101 switching protocols is counted as status_2xx" {
    var worker = WorkerMetrics{};
    worker.recordCompletion(101, 1000);
    try std.testing.expectEqual(@as(u64, 1), worker.status_2xx);
    try std.testing.expectEqual(@as(u64, 0), worker.status_other);
}

test "metrics: histogram with count but empty buckets is detected as inconsistent" {
    // 旧分布式聚合的缺陷形态：只设置 count 而不填 buckets。
    // 此时 percentile() 会穿过整个桶数组后落到 max_ns 兜底，所有分位都等于 max。
    var hist = LatencyHistogram{};
    hist.count = 10;
    hist.max_ns = 42;
    try std.testing.expect(!hist.isSelfConsistent());
    try std.testing.expectEqual(@as(u64, 42), hist.percentile(50.0));
}

test "metrics: sparse bucket transport preserves distribution across merge" {
    // 模拟两个节点各自的真实直方图
    var node_a = LatencyHistogram{};
    var node_b = LatencyHistogram{};
    var i: u64 = 0;
    while (i < 1000) : (i += 1) {
        node_a.record(1_000_000 + i * 9_000); // 1ms ~ 10ms
        node_b.record(20_000_000 + i * 30_000); // 20ms ~ 50ms
    }

    // 序列化 -> 反序列化 -> 合并（与 runDistributed 的路径一致）
    var merged = LatencyHistogram{};
    var buf_a: [8192]u8 = undefined;
    var buf_b: [8192]u8 = undefined;
    try merged.loadSparseBuckets(node_a.writeSparseBuckets(&buf_a));
    try merged.loadSparseBuckets(node_b.writeSparseBuckets(&buf_b));
    merged.count = node_a.count + node_b.count;
    merged.sum_ns = node_a.sum_ns + node_b.sum_ns;
    merged.min_ns = @min(node_a.min_ns, node_b.min_ns);
    merged.max_ns = @max(node_a.max_ns, node_b.max_ns);

    try std.testing.expect(merged.isSelfConsistent());
    try std.testing.expectEqual(@as(u64, 2000), merged.count);

    const p50 = merged.percentile(50.0);
    const p90 = merged.percentile(90.0);
    const p99 = merged.percentile(99.0);
    // 核心回归：分位绝不能坍缩到 max
    try std.testing.expect(p50 < merged.max_ns);
    try std.testing.expect(p50 <= p90);
    try std.testing.expect(p90 <= p99);
    try std.testing.expect(p50 < 12_000_000); // 中位数落在第一簇
}

test "metrics: intervalFrom subtracts cumulative buckets" {
    var prev = LatencyHistogram{};
    prev.record(500_000); // 0.5ms
    prev.record(600_000);

    var cur = LatencyHistogram{};
    cur.merge(&prev);
    cur.record(2_000_000); // 2ms
    cur.record(3_000_000);

    const itv = LatencyHistogram.intervalFrom(&cur, &prev);
    try std.testing.expectEqual(@as(u64, 2), itv.count);
    try std.testing.expectEqual(cur.count, prev.count + itv.count);
    try std.testing.expect(itv.percentile(50.0) >= 2_000_000);
    try std.testing.expect(itv.percentile(99.0) >= 2_000_000);
}

test "metrics: intervalFrom is empty when nothing new completed" {
    var cur = LatencyHistogram{};
    cur.record(1_000_000);
    const itv = LatencyHistogram.intervalFrom(&cur, &cur);
    try std.testing.expectEqual(@as(u64, 0), itv.count);
}

test "metrics: HistogramSnapshot publishes and reads consistent copies" {
    var snap = HistogramSnapshot{};
    var hist = LatencyHistogram{};
    var out = LatencyHistogram{};

    // 未发布前读者必须拿不到数据
    try std.testing.expect(!snap.read(&out));

    hist.record(1_000_000);
    snap.publish(&hist);
    try std.testing.expect(snap.read(&out));
    try std.testing.expectEqual(@as(u64, 1), out.count);

    hist.record(5_000_000);
    snap.publish(&hist);
    try std.testing.expect(snap.read(&out));
    try std.testing.expectEqual(@as(u64, 2), out.count);
    try std.testing.expectEqual(hist.bucketTotal(), out.bucketTotal());
}

test "metrics: quoteJsonField escapes control chars and fails closed on overflow" {
    var buf: [32]u8 = undefined;
    const a = quoteJsonField(&buf, "192.168.2.31").?;
    try std.testing.expectEqualStrings("\"192.168.2.31\"", a);
    // 双引号与反斜杠各自转义成两字节
    const b = quoteJsonField(&buf, "a\"b\\c").?;
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\"", b);
    // 换行转成 \n（两字节字面量，不是真换行）
    const c = quoteJsonField(&buf, "x\ny").?;
    try std.testing.expectEqualStrings("\"x\\ny\"", c);
    // 恰好放下："ab" → "ab" 共 4 字节
    var exact: [4]u8 = undefined;
    const e = quoteJsonField(&exact, "ab").?;
    try std.testing.expectEqualStrings("\"ab\"", e);
    // 溢出必须返回 null（绝不做半截取值）
    var tiny: [4]u8 = undefined;
    try std.testing.expect(quoteJsonField(&tiny, "toolong") == null);
}

test "metrics: freeReportDetails releases owned per-node details" {
    const a = std.testing.allocator;
    const nodes = try a.alloc(PerNodeMetric, 2);
    nodes[0] = .{
        .host = "192.168.2.31",
        .bind_ip = "192.168.2.34",
        .conns = 20,
        .success = true,
        .qps = 1200.0,
        .p99_ms = 3.0,
        .requests_sent = 100,
        .requests_completed = 100,
        .requests_failed = 0,
        .requests_aborted_at_stop = 0,
        .status_2xx = 100,
        .errors_connect = 0,
        .errors_timeout = 0,
        .errors_read_write = 0,
        .error_msg = null,
    };
    nodes[1] = .{
        .host = "192.168.2.32",
        .bind_ip = "192.168.2.36",
        .conns = 20,
        .success = false,
        .qps = 0.0,
        .p99_ms = 0.0,
        .requests_sent = 0,
        .requests_completed = 0,
        .requests_failed = 0,
        .requests_aborted_at_stop = 0,
        .status_2xx = 0,
        .errors_connect = 0,
        .errors_timeout = 0,
        .errors_read_write = 0,
        .error_msg = try a.dupe(u8, "ssh exec failed"),
        .worker_cpu_ids = try a.dupe(?u16, &.{ 4, null }),
    };
    var agg = AggregatedMetrics{ .per_node = nodes, .worker_cpu_ids = try a.dupe(?u16, &.{72}) };
    agg.freeReportDetails(a);
    try std.testing.expect(agg.per_node == null);
    try std.testing.expect(agg.worker_cpu_ids == null);
    // host/bind_ip 是静态字面量、不该被 free；error_msg 的 dupe 必须归还，
    // testing.allocator 会在测试结束断言全部内存已释放（否则报泄漏）。
}
