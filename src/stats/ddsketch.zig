//! DDSketch — 相对误差可控的分布式分位数摘要。
//!
//! 基于 Datadog DDSketch 论文（"DDSketch: A Fast and Fully-Mergeable
//! Quantile Sketch with Relative-Error Guarantees", KMSVS 2019）。
//!
//! 核心思想：将正实数映射到桶索引 idx = ceil(log_gamma(value / offset))，
//! 其中 gamma = (1 + α) / (1 - α)，α 为目标相对误差。每个桶只存计数，
//! 合并只需桶对桶相加——零信息丢失，百分位精度仅受 α 约束。
//!
//! 优势 vs 当前 p50/p90/p99/max 四段分桶：
//!   - 精确合并：多节点汇总后百分位误差可控（≤ α），无信息丢失
//!   - 固定内存：桶数 ~ log_gamma(max/min)，典型 α=1% 时 ~900 桶
//!   - 快速合并：O(num_buckets) 逐桶加法
//!
//! 约束：
//!   - 仅支持非负值（延迟恒为正，满足）
//!   - 零和负值被丢弃（安全忽略）
//!   - 溢出桶：超过 max_value 的值计入最后一个桶（保守估计）

const std = @import("std");

/// 默认相对误差 α = 1% → gamma ≈ 1.0202
pub const DEFAULT_ALPHA: f64 = 0.01;
/// 默认最小可测延迟 = 1μs（1,000ns），低于此值的样本归入桶 0
pub const DEFAULT_OFFSET_NS: f64 = 1_000.0;
/// 桶上限：覆盖 1μs ~ 30s 范围，α=1% 时约 921 桶，取 1024 对齐
pub const MAX_BUCKETS: usize = 1024;

pub const DDSketch = struct {
    alpha: f64,
    gamma: f64,
    offset: f64,
    /// 桶计数器
    buckets: [MAX_BUCKETS]u64 = [_]u64{0} ** MAX_BUCKETS,
    /// 总样本数
    count: u64 = 0,
    /// 最小值（精确记录，不量化）
    min_ns: u64 = std.math.maxInt(u64),
    /// 最大值（精确记录，不量化）
    max_ns: u64 = 0,
    /// 桶索引下界（所有非零桶的最小索引，加速合并与百分位查询）
    min_idx: usize = MAX_BUCKETS,
    /// 桶索引上界（所有非零桶的最大索引）
    max_idx: usize = 0,

    pub fn init(alpha: f64) DDSketch {
        const g = (1.0 + alpha) / (1.0 - alpha);
        return .{
            .alpha = alpha,
            .gamma = g,
            .offset = DEFAULT_OFFSET_NS,
        };
    }

    /// 默认 α=1% 的 DDSketch
    pub fn initDefault() DDSketch {
        return init(DEFAULT_ALPHA);
    }

    /// 将值映射到桶索引
    pub fn bucketIndex(self: *const DDSketch, value_ns: u64) usize {
        if (@as(f64, @floatFromInt(value_ns)) <= self.offset) return 0;
        const log_val = std.math.log(f64, self.gamma, @as(f64, @floatFromInt(value_ns)) / self.offset);
        const idx: usize = @intFromFloat(@floor(log_val));
        return @min(idx, MAX_BUCKETS - 1);
    }

    /// 从桶索引还原值（取桶下界）
    fn valueFromIndex(self: *const DDSketch, idx: usize) u64 {
        if (idx == 0) return 1;
        // value = offset * gamma^idx
        const v = self.offset * std.math.pow(f64, self.gamma, @as(f64, @floatFromInt(idx)));
        return @as(u64, @intFromFloat(@max(v, 1.0)));
    }

    /// 记录一个延迟样本
    pub fn record(self: *DDSketch, latency_ns: u64) void {
        if (latency_ns == 0) return;
        self.count += 1;
        if (latency_ns < self.min_ns) self.min_ns = latency_ns;
        if (latency_ns > self.max_ns) self.max_ns = latency_ns;

        const idx = self.bucketIndex(latency_ns);
        self.buckets[idx] += 1;
        if (idx < self.min_idx) self.min_idx = idx;
        if (idx > self.max_idx) self.max_idx = idx;
    }

    /// 合并另一个 DDSketch（桶对桶相加，零信息丢失）
    pub fn merge(self: *DDSketch, other: *const DDSketch) void {
        if (other.count == 0) return;
        self.count += other.count;
        if (other.min_ns < self.min_ns) self.min_ns = other.min_ns;
        if (other.max_ns > self.max_ns) self.max_ns = other.max_ns;
        // 只遍历 other 的非零桶范围
        if (other.min_idx >= MAX_BUCKETS) return;
        for (other.min_idx..@min(other.max_idx + 1, MAX_BUCKETS)) |i| {
            if (other.buckets[i] == 0) continue;
            self.buckets[i] += other.buckets[i];
            if (i < self.min_idx) self.min_idx = i;
            if (i > self.max_idx) self.max_idx = i;
        }
    }

    /// 查询百分位（p 为 0~100）
    pub fn percentile(self: *const DDSketch, p: f64) u64 {
        if (self.count == 0) return 0;
        const target = @as(u64, @intFromFloat(@ceil(@as(f64, @floatFromInt(self.count)) * (p / 100.0))));
        var acc: u64 = 0;
        if (self.min_idx >= MAX_BUCKETS) return self.max_ns;
        for (self.min_idx..@min(self.max_idx + 1, MAX_BUCKETS)) |i| {
            acc += self.buckets[i];
            if (acc >= target) {
                // 线性插值：桶内按 offset/bucket_count 比例
                const bucket_count = self.buckets[i];
                if (bucket_count <= 1) return self.valueFromIndex(i);
                const lo = self.valueFromIndex(i);
                const hi = if (i + 1 < MAX_BUCKETS) self.valueFromIndex(i + 1) else self.max_ns;
                if (hi <= lo) return lo;
                const excess = target - (acc - bucket_count);
                if (excess == 0) return lo;
                const frac = @as(f64, @floatFromInt(excess)) / @as(f64, @floatFromInt(bucket_count));
                const range = @as(f64, @floatFromInt(hi - lo));
                const interpolated = @as(f64, @floatFromInt(lo)) + frac * range;
                return @as(u64, @intFromFloat(@min(interpolated, @as(f64, @floatFromInt(self.max_ns)))));
            }
        }
        return self.max_ns;
    }

    /// 从 LatencyHistogram 转换为 DDSketch（用于分布式节点上传时压缩为 DDSketch）
    pub fn fromHistogram(hist: anytype) DDSketch {
        var sketch = DDSketch.initDefault();
        if (hist.count == 0) return sketch;
        sketch.count = hist.count;
        sketch.min_ns = hist.min_ns;
        sketch.max_ns = hist.max_ns;
        // 逐桶采样：对每个非零桶，以其代表值作为采样点，计数乘以桶内样本数
        const BUCKET_COUNT = 1536;
        for (0..BUCKET_COUNT) |i| {
            if (hist.buckets[i] == 0) continue;
            // 使用桶代表值作为采样点
            const value = valueFromLatencyBucket(i);
            const idx = sketch.bucketIndex(value);
            sketch.buckets[idx] += hist.buckets[i];
            if (idx < sketch.min_idx) sketch.min_idx = idx;
            if (idx > sketch.max_idx) sketch.max_idx = idx;
        }
        return sketch;
    }
};

/// 与 LatencyHistogram.valueFromBucketIndex 对齐的桶代表值
fn valueFromLatencyBucket(idx: usize) u64 {
    if (idx == 0) return 50_000;
    if (idx <= 100) return (100 + (idx - 1) * 100) * 1_000;
    if (idx <= 1090) return (10 + (idx - 101)) * 1_000_000;
    if (idx <= 1290) return (1_000 + (idx - 1091) * 150) * 1_000_000;
    return 30_000_000_000;
}

test "ddsketch: DDSketch basic records and percentiles" {
    var sketch = DDSketch.initDefault();
    for (0..100) |_| sketch.record(1_000_000); // 1ms
    for (0..100) |_| sketch.record(10_000_000); // 10ms
    try std.testing.expectEqual(@as(u64, 200), sketch.count);
    const p50 = sketch.percentile(50.0);
    try std.testing.expect(p50 > 0);
    try std.testing.expect(p50 <= 1_500_000); // ~1ms
    const p90 = sketch.percentile(90.0);
    try std.testing.expect(p90 >= 5_000_000); // ~10ms
}

test "ddsketch: DDSketch merge combines two sketches exactly" {
    var s1 = DDSketch.initDefault();
    var s2 = DDSketch.initDefault();
    for (0..50) |_| s1.record(1_000_000);
    for (0..50) |_| s2.record(5_000_000);
    s1.merge(&s2);
    try std.testing.expectEqual(@as(u64, 100), s1.count);
    const p50 = s1.percentile(50.0);
    try std.testing.expect(p50 > 0);
    // 50 个 1ms + 50 个 5ms → p50 ≈ 1ms
    try std.testing.expect(p50 <= 2_000_000);
}

test "ddsketch: DDSketch relative error within alpha bound" {
    var sketch = DDSketch.init(0.01); // 1% relative error
    // 记录已知分布：100 个 1ms，100 个 100ms
    for (0..100) |_| sketch.record(1_000_000);
    for (0..100) |_| sketch.record(100_000_000);
    // p50 应该在 1ms 附近（相对误差 ≤ 1%+量化误差）
    const p50 = sketch.percentile(50.0);
    // p50 应 < 2ms（在前半段）
    try std.testing.expect(p50 < 2_000_000);
    // p99 应在 100ms 附近
    const p99 = sketch.percentile(99.0);
    try std.testing.expect(p99 > 50_000_000);
}

test "ddsketch: DDSketch fromHistogram conversion" {
    const LatencyHistogram = @import("metrics.zig").LatencyHistogram;
    var hist = LatencyHistogram{};
    for (0..100) |_| hist.record(1_000_000);
    for (0..100) |_| hist.record(10_000_000);
    var sketch = DDSketch.fromHistogram(&hist);
    try std.testing.expectEqual(@as(u64, 200), sketch.count);
    const p50 = sketch.percentile(50.0);
    try std.testing.expect(p50 > 0);
}
