//! 指标基础类型：延迟直方图与请求结果计数。
const std = @import("std");

/// 纳秒级高精度延迟直方图与基准指标统计器
/// 采用对数分级桶，范围覆盖 1μs 至 60s，内存占用固定，热路径无锁零堆分配。
pub const RequestOutcomes = struct {
    success: u64 = 0,
    non_2xx: u64 = 0,
    failed: u64 = 0,

    pub fn errorRatePct(self: RequestOutcomes) ?f64 {
        const errors = @as(u128, self.non_2xx) + self.failed;
        const total = errors + self.success;
        return if (total == 0) null else 100 * @as(f64, @floatFromInt(errors)) / @as(f64, @floatFromInt(total));
    }

    pub fn delta(self: RequestOutcomes, previous: RequestOutcomes) RequestOutcomes {
        return .{
            .success = self.success -| previous.success,
            .non_2xx = self.non_2xx -| previous.non_2xx,
            .failed = self.failed -| previous.failed,
        };
    }
};

pub const LatencyHistogram = struct {
    // 桶配置：0~1000us (每10us一桶, 100桶), 1ms~100ms (每1ms一桶, 100桶), 100ms~10s (每50ms一桶, 200桶), >10s (100桶)
    // 采用更通用且连续的对数/分段线性桶：
    // 桶 0：< 100us
    // Buckets 1..100: 100us ~ 10ms (步长 100us, 100 桶)
    // Buckets 101..1090: 10ms ~ 1000ms (步长 1ms, 990 桶，消除 ±5ms 阶梯误差)
    // Buckets 1091..1290: 1s ~ 30s (步长 150ms, 200 桶)
    // 桶 1291：>= 30s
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
    /// 使用线性插值在相邻桶之间平滑百分位值，消除阶梯误差（P3-12）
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

    /// 桶内计数总和。
    pub fn bucketTotal(self: *const LatencyHistogram) u64 {
        var total: u64 = 0;
        for (self.buckets) |c| total += c;
        return total;
    }

    /// 直方图自洽性：count 必须等于桶计数之和。
    /// 若两者不等（典型错误：只设置 count 而不填 buckets），`percentile()` 会穿过
    /// 整个桶数组后落到 `max_ns` 兜底，导致输出的所有分位都等于 max。
    pub fn isSelfConsistent(self: *const LatencyHistogram) bool {
        return self.count == self.bucketTotal();
    }

    /// 稀疏序列化非零桶为 `idx:count,idx:count`。用于跨进程传输原始分布，
    /// 使分布式聚合能合并真实直方图，而不是用 4 个分位点重建分布。
    pub fn writeSparseBuckets(self: *const LatencyHistogram, out: []u8) []const u8 {
        var n: usize = 0;
        var first = true;
        for (self.buckets, 0..) |c, i| {
            if (c == 0) continue;
            const prefix = if (first) "" else ",";
            const written = std.fmt.bufPrint(out[n..], "{s}{d}:{d}", .{ prefix, i, c }) catch return out[0..n];
            n += written.len;
            first = false;
        }
        return out[0..n];
    }

    /// 区间直方图 = cur - prev（逐桶相减）。
    ///
    /// 累积直方图无法回答"这一秒的 p99 是多少"，只能回答"整轮的 p99 是多少"；
    /// 相邻两次累积快照相减即可得到区间分布，且不需要清空数据面直方图。
    /// 逐桶 `-|` 饱和相减：读者可能读到比上一次更旧的槽（发布滞后），
    /// 此时该桶差值退化为 0，而不是回绕成天文数字。
    pub fn intervalFrom(cur: *const LatencyHistogram, prev: *const LatencyHistogram) LatencyHistogram {
        var out = LatencyHistogram{};
        for (0..BUCKET_COUNT) |i| {
            const a = cur.buckets[i];
            const b = prev.buckets[i];
            const d = a -| b;
            out.buckets[i] = d;
            out.count += d;
        }
        if (out.count == 0) return out;
        out.sum_ns = cur.sum_ns -| prev.sum_ns;
        out.max_ns = cur.max_ns;
        // min_ns 无法从桶差值精确恢复，用区间内的整体最小值近似（只影响展示）
        out.min_ns = cur.min_ns;
        return out;
    }

    /// 解析 `writeSparseBuckets` 的输出并累加进当前直方图（fail-closed）。
    pub fn loadSparseBuckets(self: *LatencyHistogram, text: []const u8) !void {
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |item| {
            if (item.len == 0) continue;
            const colon = std.mem.indexOfScalar(u8, item, ':') orelse return error.BadBucketEncoding;
            const idx = try std.fmt.parseInt(usize, item[0..colon], 10);
            const cnt = try std.fmt.parseInt(u64, item[colon + 1 ..], 10);
            if (idx >= BUCKET_COUNT) return error.BucketIndexOutOfRange;
            self.buckets[idx] +|= cnt;
        }
    }
};

/// 单写者 / 多读者直方图快照（P3-2 区间分位的基础设施）。
///
/// 数据面直方图是 Worker 私有的可变状态，监控循环直接读会撕裂（torn read）。
/// 这里用「多槽轮转 + 发布序号校验」把发布与读取解耦：
/// * 写者（Worker 线程）把当前直方图整块拷进下一槽，再 release 推进 `active`，
///   读侧拿到的永远是完整的一份；
/// * 读者只做一次整块拷贝（12KB memcpy，微秒级），并用 `seq` 前后比对识别
///   "拷贝期间发生了 SLOT_COUNT 次以上发布"的极端情况（此时丢弃本次样本，
///   由调用方沿用上一次快照，绝不输出撕裂的分位）。
/// 槽数 3 是刻意选择：采样周期 >= 200ms，读者拷贝期间写者最多推进一次，
/// 因此旧槽不会在拷贝过程被复用。
pub const HistogramSnapshot = struct {
    pub const SLOT_COUNT = 3;

    slots: [SLOT_COUNT]LatencyHistogram = .{ .{}, .{}, .{} },
    active: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    /// 写者调用（Worker 线程，单写者）。
    pub fn publish(self: *HistogramSnapshot, src: *const LatencyHistogram) void {
        const cur: usize = @intCast(self.active.load(.monotonic));
        const next: u8 = @intCast((cur + 1) % SLOT_COUNT);
        self.slots[next] = src.*;
        _ = self.seq.fetchAdd(1, .monotonic);
        self.active.store(next, .release);
    }

    /// 读者调用（监控线程）。返回 false 表示"尚无可信快照"，调用方必须跳过，
    /// 不得把 `out`（未初始化或上一次的值）当成本次数据。
    pub fn read(self: *HistogramSnapshot, out: *LatencyHistogram) bool {
        const seq0 = self.seq.load(.acquire);
        if (seq0 == 0) return false;
        const idx: usize = @intCast(self.active.load(.acquire));
        out.* = self.slots[idx];
        const seq1 = self.seq.load(.acquire);
        if (seq1 == seq0) return true;
        // 一次发布无妨（写的是另一个槽），两次以上则旧槽可能已被覆写
        return (seq1 -% seq0) < SLOT_COUNT;
    }
};
