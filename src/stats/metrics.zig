const std = @import("std");
const time = @import("time.zig");
const environ_mod = @import("environ.zig");
const swallowed = @import("../swallowed.zig");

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

const OfferedLoad = struct {
    target_qps: ?u64,
    sent_qps: ?f64,
    shortfall_qps: ?f64,
};

fn offeredLoad(target_qps: u64, sent: u64, duration_s: f64) OfferedLoad {
    const has_window = std.math.isFinite(duration_s) and duration_s > 0;
    const sent_qps: ?f64 = if (has_window) @as(f64, @floatFromInt(sent)) / duration_s else null;
    return .{
        .target_qps = if (target_qps > 0) target_qps else null,
        .sent_qps = sent_qps,
        .shortfall_qps = if (target_qps > 0 and sent_qps != null)
            @max(0, @as(f64, @floatFromInt(target_qps)) - sent_qps.?)
        else
            null,
    };
}

/// 分布式单个 endpoint/节点的明细快照（供 --json 的 "nodes" 数组与报表消费）。
///
/// 内存所有权：host/bind_ip 借用 ZlbenchConfig 内部字符串（其生命周期覆盖到
/// main.zig 打印完成，runDistributed 只拷贝这些切片、不拥有它们）；error_msg
/// 和 worker_cpu_ids 由 AggregatedMetrics.freeReportDetails 释放。
/// 单机路径与非采集路径下整份数组不存在（per_node == null），不产生任何堆占用。
pub const PerNodeMetric = struct {
    generator: ?GeneratorMetrics = null,
    worker_cpu_ids: ?[]?u16 = null,
    host: []const u8,
    bind_ip: []const u8,
    conns: usize,
    success: bool,
    qps: f64,
    p99_ms: f64,
    duration_s: f64 = 0.0,
    target_rate_qps: u64 = 0,
    drain_duration_s: f64 = 0.0,
    requests_sent: u64,
    requests_completed: u64,
    requests_failed: u64,
    requests_aborted_at_stop: u64,
    requests_drained_completed: u64 = 0,
    requests_drained_failed: u64 = 0,
    requests_drained_non_2xx: u64 = 0,
    status_2xx: u64,
    errors_connect: u64,
    errors_timeout: u64,
    errors_read_write: u64,
    client_samples: u64 = 0,
    client_softnet_drops: ?u64 = null,
    client_cpu_pct_peak: f64 = 0.0,
    client_saturation: []const u8 = "none",
    error_msg: ?[]const u8,
};

/// 把 s 写成 JSON 字符串字面量（含引号与转义）放进 buf，返回其切片；溢出返回 null。
/// fail-closed：宁可让调用方判定"放不下"而放弃整份输出，也不吐半截非法 JSON。
fn quoteJsonField(buf: []u8, s: []const u8) ?[]const u8 {
    if (buf.len < 2) return null;
    var i: usize = 1;
    buf[0] = '"';
    for (s) |ch| {
        var tmp = [1]u8{ch};
        var piece: []const u8 = undefined;
        switch (ch) {
            '"' => piece = "\\\"",
            '\\' => piece = "\\\\",
            '\n' => piece = "\\n",
            '\r' => piece = "\\r",
            '\t' => piece = "\\t",
            else => {
                if (ch < 0x20) {
                    if (i + 6 > buf.len - 1) return null; // \u00xx 固定 6 字节，预留收尾引号
                    const r = std.fmt.bufPrint(buf[i..], "\\u{x:0>4}", .{ch}) catch return null;
                    i += r.len;
                    continue;
                }
                piece = tmp[0..];
            },
        }
        if (i + piece.len > buf.len - 1) return null;
        @memcpy(buf[i..][0..piece.len], piece);
        i += piece.len;
    }
    if (i + 1 > buf.len) return null;
    buf[i] = '"';
    return buf[0 .. i + 1];
}

/// 聚合所有 Worker 线程后的全局统计报表
pub const AggregatedMetrics = struct {
    generator: GeneratorMetrics = .{},
    worker_cpu_ids: ?[]?u16 = null,
    measurement_start_unix_ns: ?u64 = null,
    measurement_end_unix_ns: ?u64 = null,
    total_workers: usize = 0,
    concurrency: usize = 0,
    streams_per_conn: usize = 1,
    duration_s: f64 = 0.0,
    drain_duration_s: f64 = 0.0,

    requests_sent: u64 = 0,
    requests_completed: u64 = 0,
    requests_failed: u64 = 0,
    requests_aborted_at_stop: u64 = 0,
    requests_inflight: u64 = 0,
    requests_drained_completed: u64 = 0,
    requests_drained_failed: u64 = 0,
    requests_drained_non_2xx: u64 = 0,
    valid: bool = false,
    validity_reason: []const u8 = "not_evaluated",
    /// true = 被 SIGINT/SIGTERM 提前中止，本报表为部分数据（口径见 README）
    aborted: bool = false,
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
    target_rate_qps: u64 = 0,
    /// 仅下行（bytes_received）吞吐，保留旧口径兼容既有报表与门禁脚本。
    throughput_mb_s: f64 = 0.0,
    /// 双向吞吐（bytes_sent + bytes_received）。上传型负载只看下行会严重低估带宽。
    throughput_bidi_mb_s: f64 = 0.0,

    // ── 客户端饱和指标（P2-3）────────────────────────────────────────────
    // 由调用方在压测结束后从 saturation.Monitor 填入。命名带 client_ 前缀，
    // 避免和被测系统的 CPU/内存混在一起看。
    /// 采样区间数（0 = 本次运行没有区间采样，下面的字段都不可用）
    client_samples: u64 = 0,
    /// none / warning / critical
    client_saturation: []const u8 = "none",
    client_cpu_pct_peak: f64 = 0.0,
    client_softnet_drops: u64 = 0,
    client_retrans_segs: u64 = 0,
    client_rss_kb_peak: u64 = 0,
    client_fds_peak: u64 = 0,

    /// 分布式各 endpoint 明细；仅 runDistributed(collect_per_node=true) 时填充，
    /// 其余路径（单机、ladder/soak/adaptive/capacity 的子聚合）恒为 null，不持有堆。
    per_node: ?[]PerNodeMetric = null,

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
            agg.generator.merge(w.generator);
            agg.requests_sent += w.requests_sent;
            agg.requests_completed += w.requests_completed;
            agg.requests_failed += w.requests_failed;
            agg.requests_aborted_at_stop += w.requests_aborted_at_stop;
            agg.requests_drained_completed += w.requests_drained_completed;
            agg.requests_drained_failed += w.requests_drained_failed;
            agg.requests_drained_non_2xx += w.requests_drained_non_2xx;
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

        agg.finalize(tolerate_errors);

        if (agg.handshake_count > 0) {
            agg.handshake_avg_ms = (@as(f64, @floatFromInt(hs_sum)) / @as(f64, @floatFromInt(agg.handshake_count))) / 1_000_000.0;
        }

        return agg;
    }

    /// 聚合/合并完成后重算守恒式、有效性与派生速率。
    /// 分布式编排合并各节点计数后必须调用本函数，禁止直接写死 `valid = true`。
    pub fn finalize(self: *AggregatedMetrics, tolerate_errors: bool) void {
        const terminal = self.requests_completed + self.requests_failed + self.requests_drained_completed + self.requests_drained_failed + self.requests_aborted_at_stop;
        self.requests_inflight = if (self.requests_sent >= terminal) self.requests_sent - terminal else 0;
        const status_total = self.status_2xx + self.status_3xx + self.status_4xx + self.status_5xx + self.status_other;
        self.validity_reason = self.computeValidityReason(status_total, terminal, tolerate_errors);
        self.valid = std.mem.eql(u8, self.validity_reason, "valid");

        if (self.duration_s > 0.0) {
            const d = self.duration_s;
            self.qps = @as(f64, @floatFromInt(self.requests_completed)) / d;
            self.throughput_mb_s = (@as(f64, @floatFromInt(self.bytes_received)) / (1024.0 * 1024.0)) / d;
            self.throughput_bidi_mb_s = (@as(f64, @floatFromInt(self.bytes_received + self.bytes_sent)) / (1024.0 * 1024.0)) / d;
        }
    }

    /// 释放选配的绑核明细和节点报表；节点 host/bind_ip 借用配置。
    pub fn freeReportDetails(self: *AggregatedMetrics, allocator: std.mem.Allocator) void {
        if (self.worker_cpu_ids) |ids| allocator.free(ids);
        self.worker_cpu_ids = null;
        const nodes = self.per_node orelse return;
        for (nodes) |*n| {
            if (n.error_msg) |m| allocator.free(m);
            if (n.worker_cpu_ids) |ids| allocator.free(ids);
        }
        allocator.free(nodes);
        self.per_node = null;
    }

    fn computeValidityReason(self: *const AggregatedMetrics, status_total: u64, terminal: u64, tolerate_errors: bool) []const u8 {
        if (!std.math.isFinite(self.duration_s) or self.duration_s <= 0.0) return "invalid_measurement_window";
        if (self.requests_sent == 0) return "zero_requests_sent";
        if (self.requests_inflight != 0 or self.requests_sent != terminal) return "request_count_not_conserved";
        if (status_total != self.requests_completed) return "response_status_count_mismatch";
        if (self.latency.count != self.requests_completed or self.failure_latency.count != self.requests_failed) return "latency_sample_count_mismatch";
        if (self.requests_aborted_at_stop != 0) return "drain_incomplete";
        if (tolerate_errors) return "valid";
        // 严格门禁（默认 fail-closed）：
        if (self.requests_drained_non_2xx != 0) return "non_2xx_response";
        if (self.requests_completed == 0 or self.status_2xx == 0) return "no_successful_2xx_response";
        if (self.requests_failed != 0 or self.requests_drained_failed != 0 or self.errors_connect != 0 or self.errors_timeout != 0 or self.errors_read_write != 0) return "request_or_transport_errors";
        if (self.requests_drained_non_2xx != 0 or self.status_3xx != 0 or self.status_4xx != 0 or self.status_5xx != 0 or self.status_other != 0) return "non_2xx_response";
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
        std.debug.print("Drain:          {d:.3} s\n", .{self.drain_duration_s});
        std.debug.print("-------------------------------------------------------------------\n", .{});
        std.debug.print("Requests:       {d} total, {d} completed\n", .{ self.requests_sent, self.requests_completed });
        std.debug.print("Terminal:       failed={d}, aborted_at_stop={d}, inflight={d}, success_2xx={d}\n", .{
            self.requests_failed, self.requests_aborted_at_stop, self.requests_inflight, self.status_2xx,
        });
        std.debug.print("Drain:          completed={d}, failed={d}, non_2xx={d} (excluded from measurement rates/latency)\n", .{ self.requests_drained_completed, self.requests_drained_failed, self.requests_drained_non_2xx });
        std.debug.print("Sample valid:   {s} ({s})\n", .{ if (self.valid) "true" else "false", self.validity_reason });
        if (self.aborted) std.debug.print("!!! 报表为部分数据：运行被 SIGINT/SIGTERM 提前中止\n", .{});
        std.debug.print("Throughput:     {d:.2} req/sec (recv {d:.2} MB/s, bidi {d:.2} MB/s)\n", .{ self.qps, self.throughput_mb_s, self.throughput_bidi_mb_s });
        if (self.client_samples > 0) {
            std.debug.print("Client Side:    {s} (cpu peak {d:.0}%, softnet drops {d}, retrans {d}, rss {d} MB, fds {d})\n", .{
                self.client_saturation,
                self.client_cpu_pct_peak,
                self.client_softnet_drops,
                self.client_retrans_segs,
                self.client_rss_kb_peak / 1024,
                self.client_fds_peak,
            });
        }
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
        var swallowed_buf: [512]u8 = undefined;
        const swallowed_summary = swallowed.formatNonZero(&swallowed_buf);
        if (swallowed_summary.len > 0) {
            var line_buf: [600]u8 = undefined;
            if (std.fmt.bufPrint(&line_buf, "Warning: swallowed error counts: {s}\n", .{swallowed_summary})) |line| {
                var written: usize = 0;
                while (written < line.len) {
                    const n = std.c.write(2, line[written..].ptr, line.len - written);
                    if (n <= 0) break;
                    written += @intCast(n);
                }
            } else |_| {}
        }
    }

    /// JSON 格式序列化（供自动化压测脚本与报表直接解析，输出至标准输出 STDOUT）
    pub fn printJson(self: *const AggregatedMetrics) void {
        self.printJsonWithEnv(null);
    }

    /// 带环境元数据的 JSON（P3-1）：`environment` 段让报告自证测量条件。
    pub fn printJsonWithEnv(self: *const AggregatedMetrics, env: ?*const environ_mod.Environment) void {
        var env_json_buf: [1024]u8 = undefined;
        var prefix_buf: [1100]u8 = undefined;
        var prefix: []const u8 = "";
        if (env) |e| {
            const ej = e.toJson(&env_json_buf);
            prefix = std.fmt.bufPrint(&prefix_buf, "  \"environment\": {s},\n", .{ej}) catch "";
        }
        self.printJsonParts(prefix);
    }

    fn printJsonParts(self: *const AggregatedMetrics, env_prefix: []const u8) void {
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

        // 稀疏桶串（典型 100~300 个非零桶 ≈ 2~4KB）需要独立缓冲，
        // 成功与失败桶分别编码。预留失败直方图的空间，溢出时仍 fail-closed。
        var bucket_buf: [24 * 1024]u8 = undefined;
        const buckets_str = self.latency.writeSparseBuckets(&bucket_buf);
        // 每项最多 4 位索引、20 位计数和两个分隔符。
        var failed_bucket_buf: [LatencyHistogram.BUCKET_COUNT * 26]u8 = undefined;
        const failed_buckets = self.failure_latency.writeSparseBuckets(&failed_bucket_buf);
        const failed_min_ns = if (self.failure_latency.count > 0) self.failure_latency.min_ns else 0;
        const lat_min_ns: u64 = if (self.latency.count > 0) self.latency.min_ns else 0;

        // 单次 bufPrint 最多接受 32 个参数，字段一多必须分段写进同一缓冲。
        // 任一段溢出都 fail-closed（不输出半个 JSON，让门禁看到空输出而失败）。
        var json_buf: [106 * 1024]u8 = undefined;
        var n: usize = 0;

        const part1 = std.fmt.bufPrint(json_buf[n..],
            \\{{
            \\{s}  "threads": {d},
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
            \\  "aborted": {},
            \\  "validity_reason": "{s}",
            \\  "latency_samples": {d},
            \\  "failed_latency_samples": {d},
            \\  "qps": {d:.2},
            \\  "throughput_mb_s": {d:.2},
            \\  "throughput_bidi_mb_s": {d:.2},
            \\  "bytes_sent": {d},
            \\  "bytes_received": {d},
            \\  "handshake_avg_ms": {d:.2},
            \\  "client_samples": {d},
            \\  "client_saturation": "{s}",
            \\  "client_cpu_pct_peak": {d:.1},
            \\  "client_softnet_drops": {d},
            \\  "client_retrans_segs": {d},
            \\  "client_rss_kb_peak": {d},
            \\  "client_fds_peak": {d},
            \\
        , .{
            env_prefix,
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
            self.aborted,
            self.validity_reason,
            self.latency.count,
            self.failure_latency.count,
            self.qps,
            self.throughput_mb_s,
            self.throughput_bidi_mb_s,
            self.bytes_sent,
            self.bytes_received,
            self.handshake_avg_ms,
            self.client_samples,
            self.client_saturation,
            self.client_cpu_pct_peak,
            self.client_softnet_drops,
            self.client_retrans_segs,
            self.client_rss_kb_peak,
            self.client_fds_peak,
        }) catch {
            std.debug.print("FATAL: printJson overflow writing part1; emitting no JSON — gate must fail-closed.\n", .{});
            return;
        };
        n += part1.len;

        const part2 = std.fmt.bufPrint(json_buf[n..],
            \\  "drain_duration_s": {d:.3},
            \\  "offered_load": {f},
            \\  "generator": {f},
            \\  "worker_cpu_ids": {f},
            \\  "measurement_start_unix_ns": {f},
            \\  "measurement_end_unix_ns": {f},
            \\  "requests_drained_completed": {d},
            \\  "requests_drained_failed": {d},
            \\  "requests_drained_non_2xx": {d},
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
            self.drain_duration_s,
            std.json.fmt(offeredLoad(self.target_rate_qps, self.requests_sent, self.duration_s), .{}),
            std.json.fmt(self.generator, .{}),
            std.json.fmt(self.worker_cpu_ids, .{}),
            std.json.fmt(self.measurement_start_unix_ns, .{}),
            std.json.fmt(self.measurement_end_unix_ns, .{}),
            self.requests_drained_completed,
            self.requests_drained_failed,
            self.requests_drained_non_2xx,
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
            std.debug.print("FATAL: printJson overflow writing part2; emitting no JSON — gate must fail-closed.\n", .{});
            return;
        };
        n += part2.len;

        const part3 = std.fmt.bufPrint(json_buf[n..],
            \\  "latency_co_ms": {{
            \\    "min": {d:.3},
            \\    "mean": {d:.3},
            \\    "p50": {d:.3},
            \\    "p90": {d:.3},
            \\    "p99": {d:.3},
            \\    "p999": {d:.3},
            \\    "max": {d:.3}
            \\  }},
            \\  "latency_stats": {{ "count": {d}, "sum_ns": {d}, "min_ns": {d}, "max_ns": {d} }},
            \\  "latency_buckets": "{s}",
            \\  "failed_latency_stats": {{ "count": {d}, "sum_ns": {d}, "min_ns": {d}, "max_ns": {d} }},
            \\  "failed_latency_buckets": "{s}"
        , .{
            co_min_ms,
            co_mean_ms,
            co_p50_ms,
            co_p90_ms,
            co_p99_ms,
            co_p999_ms,
            co_max_ms,
            self.latency.count,
            self.latency.sum_ns,
            lat_min_ns,
            self.latency.max_ns,
            buckets_str,
            self.failure_latency.count,
            self.failure_latency.sum_ns,
            failed_min_ns,
            self.failure_latency.max_ns,
            failed_buckets,
        }) catch {
            std.debug.print("FATAL: printJson overflow writing part3; emitting no JSON — gate must fail-closed.\n", .{});
            return;
        };
        n += part3.len;

        // per-node 明细数组（仅分布式采集路径非空）。单机路径不进入此分支，
        if (self.per_node) |nodes| {
            if (nodes.len > 0) {
                const nh = std.fmt.bufPrint(json_buf[n..], ",\n  \"nodes\": [\n", .{}) catch {
                    std.debug.print("FATAL: printJson overflow writing nodes header; emitting no JSON — gate must fail-closed.\n", .{});
                    return;
                };
                n += nh.len;
                for (nodes, 0..) |nd, i| {
                    if (i > 0) {
                        const cm = std.fmt.bufPrint(json_buf[n..], ",\n", .{}) catch {
                            std.debug.print("FATAL: printJson overflow writing node separator; emitting no JSON — gate must fail-closed.\n", .{});
                            return;
                        };
                        n += cm.len;
                    }
                    var hb: [160]u8 = undefined;
                    var bb: [160]u8 = undefined;
                    var eb: [1024]u8 = undefined;
                    const host_j = quoteJsonField(&hb, nd.host) orelse {
                        std.debug.print("FATAL: printJson node host too long; emitting no JSON — gate must fail-closed.\n", .{});
                        return;
                    };
                    const bind_j = quoteJsonField(&bb, nd.bind_ip) orelse {
                        std.debug.print("FATAL: printJson node bind_ip too long; emitting no JSON — gate must fail-closed.\n", .{});
                        return;
                    };
                    const err_j: []const u8 = if (nd.error_msg) |m| (quoteJsonField(&eb, m) orelse {
                        std.debug.print("FATAL: printJson node error_msg too long; emitting no JSON — gate must fail-closed.\n", .{});
                        return;
                    }) else "null";
                    const obj = std.fmt.bufPrint(json_buf[n..], "    {{ \"host\": {s}, \"bind_ip\": {s}, \"conns\": {d}, \"success\": {}, \"qps\": {d:.2}, \"p99_ms\": {d:.3}, \"duration_s\": {d:.3}, \"drain_duration_s\": {d:.3}, \"offered_load\": {f}, \"generator\": {f}, \"worker_cpu_ids\": {f}, \"requests_sent\": {d}, \"requests_completed\": {d}, \"requests_failed\": {d}, \"requests_aborted_at_stop\": {d}, \"requests_drained_completed\": {d}, \"requests_drained_failed\": {d}, \"requests_drained_non_2xx\": {d}, \"status_2xx\": {d}, \"errors_connect\": {d}, \"errors_timeout\": {d}, \"errors_read_write\": {d}, \"client_samples\": {d}, \"client_cpu_pct_peak\": {d:.1}, \"client_saturation\": \"{s}\", \"error_msg\": {s} }}", .{
                        host_j,
                        bind_j,
                        nd.conns,
                        nd.success,
                        nd.qps,
                        nd.p99_ms,
                        nd.duration_s,
                        nd.drain_duration_s,
                        std.json.fmt(offeredLoad(nd.target_rate_qps, nd.requests_sent, nd.duration_s), .{}),
                        std.json.fmt(nd.generator, .{}),
                        std.json.fmt(nd.worker_cpu_ids, .{}),
                        nd.requests_sent,
                        nd.requests_completed,
                        nd.requests_failed,
                        nd.requests_aborted_at_stop,
                        nd.requests_drained_completed,
                        nd.requests_drained_failed,
                        nd.requests_drained_non_2xx,
                        nd.status_2xx,
                        nd.errors_connect,
                        nd.errors_timeout,
                        nd.errors_read_write,
                        nd.client_samples,
                        nd.client_cpu_pct_peak,
                        nd.client_saturation,
                        err_j,
                    }) catch {
                        std.debug.print("FATAL: printJson overflow writing node entry; emitting no JSON — gate must fail-closed.\n", .{});
                        return;
                    };
                    n += obj.len;
                }
                const ncl = std.fmt.bufPrint(json_buf[n..], "\n  ]", .{}) catch {
                    std.debug.print("FATAL: printJson overflow closing nodes; emitting no JSON — gate must fail-closed.\n", .{});
                    return;
                };
                n += ncl.len;
            }
        }

        // 根对象收尾：part3 以 "failed_latency_buckets" 行（含结尾换行）结束，这里补 '}'。
        const tail = std.fmt.bufPrint(json_buf[n..], "}}\n", .{}) catch {
            std.debug.print("FATAL: printJson overflow writing closing brace; emitting no JSON — gate must fail-closed.\n", .{});
            return;
        };
        n += tail.len;

        writeStdout(json_buf[0..n]);
    }
};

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
