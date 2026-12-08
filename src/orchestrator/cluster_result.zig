//! 集群结果/时钟与直方图解析。
//!
//! 从 cluster_worker.zig 拆出（按结果回收职责重构）。这里只做 clock bound、
//! live 采样与失败直方图的解析/合并，不持有 WorkerCtx。

const std = @import("std");
const time = @import("../stats/time.zig");
const metrics = @import("../stats/metrics.zig");
const runner = @import("../scenarios/runner.zig");
const cluster_types = @import("cluster_types.zig");
const NodeResult = cluster_types.NodeResult;
const LiveInterval = cluster_types.LiveInterval;
const live_clock_budget_ns = cluster_types.live_clock_budget_ns;
const ClockCheck = cluster_types.ClockCheck;
const LiveEndpoint = cluster_types.LiveEndpoint;


/// 分布式执行工作上下文
pub const ClockReading = struct {
    monotonic_before_ns: u64,
    wall_ns: u64,
    monotonic_after_ns: u64,

    pub fn capture() ClockReading {
        const before = time.nanoTimestamp();
        const wall = time.wallNs();
        return .{ .monotonic_before_ns = before, .wall_ns = wall, .monotonic_after_ns = time.nanoTimestamp() };
    }

    fn followsWithoutStep(end: ClockReading, start: ClockReading) bool {
        if (start.wall_ns == 0 or end.wall_ns < start.wall_ns or
            start.monotonic_before_ns == 0 or start.monotonic_after_ns < start.monotonic_before_ns or
            end.monotonic_before_ns < start.monotonic_after_ns or end.monotonic_after_ns < end.monotonic_before_ns)
            return false;
        // Each wall read falls between two monotonic reads. The elapsed wall
        // time must fit the range of possible monotonic durations.
        const elapsed = end.wall_ns - start.wall_ns;
        return elapsed >= end.monotonic_before_ns - start.monotonic_after_ns and
            elapsed <= end.monotonic_after_ns - start.monotonic_before_ns;
    }
};

pub fn readClockCheck(obj: std.json.ObjectMap, started: ?ClockReading, ended: ?ClockReading) ?ClockCheck {
    const remote = obj.get("wall_clock_ns") orelse return null;
    if (remote != .integer or remote.integer <= 0) return null;
    return clockCheck(@intCast(remote.integer), started, ended);
}

pub fn clockCheck(remote_wall_ns: u64, started: ?ClockReading, ended: ?ClockReading) ?ClockCheck {
    const start = started orelse return null;
    const end = ended orelse return null;
    if (remote_wall_ns == 0 or !end.followsWithoutStep(start)) return null;
    // The peer sampled between the controller's sending and receiving timestamps.
    const min = std.math.cast(i64, @as(i128, remote_wall_ns) - @as(i128, end.wall_ns)) orelse return null;
    const max = std.math.cast(i64, @as(i128, remote_wall_ns) - @as(i128, start.wall_ns)) orelse return null;
    return .{ .min_offset_ns = min, .max_offset_ns = max, .out_of_budget = min > live_clock_budget_ns or max < -live_clock_budget_ns };
}

test "cluster: a controller wall-clock step does not produce an offset bound" {
    const epoch = 1_800_000_000_000_000_000;
    const start: ClockReading = .{
        .monotonic_before_ns = 1_000_000_000,
        .wall_ns = epoch,
        .monotonic_after_ns = 1_000_000_020,
    };
    const end: ClockReading = .{
        .monotonic_before_ns = 1_500_000_000,
        .wall_ns = epoch + 500_000_005,
        .monotonic_after_ns = 1_500_000_020,
    };

    var obj: std.json.ObjectMap = .{};
    defer obj.deinit(std.testing.allocator);
    try obj.put(std.testing.allocator, "wall_clock_ns", .{ .integer = epoch - 300_000_000 });
    const steady = readClockCheck(obj, start, end).?;
    try std.testing.expect(steady.out_of_budget);
    try std.testing.expectEqual(@as(i64, -800_000_005), steady.min_offset_ns);
    try std.testing.expectEqual(@as(i64, -300_000_000), steady.max_offset_ns);

    var stepped = end;
    stepped.wall_ns += 200_000_000;
    try std.testing.expect(readClockCheck(obj, start, stepped) == null);
    stepped.wall_ns = end.wall_ns - 200_000_000;
    try std.testing.expect(readClockCheck(obj, start, stepped) == null);
}

pub fn stateFromPhase(phase: runner.Phase) @FieldType(LiveEndpoint, "state") {
    return switch (phase) {
        .scheduled => .scheduled,
        .warming_up => .warming_up,
        .measuring => .measuring,
        .draining => .draining,
        .stopping => .stopping,
    };
}

pub fn parseLiveInterval(allocator: std.mem.Allocator, value: std.json.Value) ?LiveInterval {
    if (value != .object) return null;
    const parsed = std.json.parseFromValue(LiveInterval, allocator, value, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    var sample = parsed.value;
    if (!std.math.isFinite(sample.t_s) or sample.t_s <= 0 or !std.math.isFinite(sample.interval_s) or sample.interval_s <= 0 or
        !std.math.isFinite(sample.qps) or sample.qps < 0 or !std.math.isFinite(sample.p99_ms) or sample.p99_ms < 0) return null;
    sample.histogram = readLiveHistogram(allocator, value.object.get("latency_histogram"));
    if (sample.rss_kb == 0) sample.rss_kb = null;
    if (sample.fds == 0) sample.fds = null;
    return sample;
}

pub fn readLiveHistogram(allocator: std.mem.Allocator, encoded: ?std.json.Value) ?metrics.LatencyHistogram {
    const value = encoded orelse return null;
    const Wire = struct { version: u32, count: u64, max_ns: u64, buckets: []const u8 };
    const parsed = std.json.parseFromValue(Wire, allocator, value, .{}) catch return null;
    defer parsed.deinit();
    const wire = parsed.value;
    if (wire.version != 1 or wire.count > std.math.maxInt(i64) or wire.max_ns > std.math.maxInt(i64)) return null;
    var histogram: metrics.LatencyHistogram = .{ .count = wire.count, .max_ns = wire.max_ns };
    histogram.loadSparseBuckets(wire.buckets) catch return null;
    var total: u128 = 0;
    for (histogram.buckets) |count| total += count;
    return if (total == wire.count) histogram else null;
}

pub fn readWorkerCpuIds(allocator: std.mem.Allocator, value: std.json.Value, threads: usize) ?[]?u16 {
    if (value != .array or value.array.items.len != threads) return null;
    const parsed = std.json.parseFromValue([]?u16, allocator, value, .{}) catch return null;
    defer parsed.deinit();
    return allocator.dupe(?u16, parsed.value) catch null;
}

pub fn readFailureHistogram(allocator: std.mem.Allocator, stats: ?std.json.Value, buckets: ?std.json.Value) ?metrics.LatencyHistogram {
    const stats_value = stats orelse return null;
    const buckets_value = buckets orelse return null;
    if (buckets_value != .string) return null;
    const Wire = struct { count: u64, sum_ns: u128, min_ns: u64, max_ns: u64 };
    const parsed = std.json.parseFromValue(Wire, allocator, stats_value, .{}) catch return null;
    defer parsed.deinit();
    const wire = parsed.value;
    if (wire.min_ns > wire.max_ns or
        wire.sum_ns < @as(u128, wire.min_ns) * wire.count or
        wire.sum_ns > @as(u128, wire.max_ns) * wire.count)
    {
        return null;
    }
    var histogram = metrics.LatencyHistogram{
        .count = wire.count,
        .min_ns = wire.min_ns,
        .max_ns = wire.max_ns,
        .sum_ns = wire.sum_ns,
    };
    histogram.loadSparseBuckets(buckets_value.string) catch return null;
    var total: u128 = 0;
    for (histogram.buckets) |count| total += count;
    return if (total == wire.count) histogram else null;
}

pub fn mergeFailureHistogram(dest: *metrics.LatencyHistogram, node: *const NodeResult) bool {
    const histogram = if (node.failure_latency) |*value| value else return false;
    if (histogram.count != node.requests_failed) return false;
    dest.merge(histogram);
    return true;
}
