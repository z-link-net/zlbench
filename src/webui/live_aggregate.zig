const std = @import("std");
const cluster = @import("../orchestrator/cluster.zig");
const metrics = @import("../stats/metrics.zig");

const max_skew_ns = 150_000_000;
const max_age_ns = 3_000_000_000;

pub const Aggregate = struct {
    endpoint_count: usize,
    window_start_ns: u64,
    window_end_ns: u64,
    max_window_skew_ms: f64,
    qps: f64,
    mb_s: f64,
    outcomes: metrics.RequestOutcomes,
    error_rate_pct: ?f64,
    latency_sample_count: ?u64,
    p50_ms: ?f64,
    p99_ms: ?f64,
};

pub const Window = struct {
    earliest_start: u64,
    latest_start: u64,
    earliest_end: u64,
    latest_end: u64,
    shortest_ns: u64,

    fn init(sample: cluster.LiveInterval) Window {
        return fromBounds(sample.window_start_ns, sample.window_end_ns);
    }

    pub fn fromBounds(start_ns: u64, end_ns: u64) Window {
        return .{
            .earliest_start = start_ns,
            .latest_start = start_ns,
            .earliest_end = end_ns,
            .latest_end = end_ns,
            .shortest_ns = end_ns - start_ns,
        };
    }

    fn add(self: Window, sample: cluster.LiveInterval) ?Window {
        return self.addBounds(sample.window_start_ns, sample.window_end_ns);
    }

    pub fn addBounds(self: Window, start_ns: u64, end_ns: u64) ?Window {
        const next: Window = .{
            .earliest_start = @min(self.earliest_start, start_ns),
            .latest_start = @max(self.latest_start, start_ns),
            .earliest_end = @min(self.earliest_end, end_ns),
            .latest_end = @max(self.latest_end, end_ns),
            .shortest_ns = @min(self.shortest_ns, end_ns - start_ns),
        };
        if (next.skew() > @min(max_skew_ns, next.shortest_ns / 5)) return null;
        return next;
    }

    fn skew(self: Window) u64 {
        return @max(self.latest_start - self.earliest_start, self.latest_end - self.earliest_end);
    }
};

fn freshSample(sample: ?cluster.LiveInterval, received_ns: u64, now_ns: u64) ?cluster.LiveInterval {
    const value = sample orelse return null;
    if (received_ns == 0 or now_ns -| received_ns > max_age_ns) return null;
    if (value.window_start_ns == 0 or value.window_end_ns <= value.window_start_ns) return null;
    if (value.requests == null or value.outcomes == null) return null;
    return value;
}

pub fn summarize(endpoints: []const cluster.LiveEndpoint, now_ns: u64) ?Aggregate {
    if (endpoints.len == 0 or endpoints[0].selected_count != endpoints.len) return null;
    if (clockOutOfBudget(endpoints)) return null;
    for (endpoints) |node| {
        if (node.state != .measuring or node.selected_count != endpoints.len) return null;
    }
    const first = endpoints[0];
    if (freshSample(first.sample, first.sample_received_ns, now_ns)) |sample| {
        if (aggregateWindow(endpoints, sample, now_ns)) |summary| return summary;
    }
    if (freshSample(first.previous_sample, first.previous_sample_received_ns, now_ns)) |sample| {
        return aggregateWindow(endpoints, sample, now_ns);
    }
    return null;
}

pub fn clockOutOfBudget(endpoints: []const cluster.LiveEndpoint) bool {
    // Include the controller's reference offset and compare only proven separation.
    var latest_lower: i64 = 0;
    var earliest_upper: i64 = 0;
    for (endpoints) |node| {
        const clock = node.clock_check orelse continue;
        latest_lower = @max(latest_lower, clock.min_offset_ns);
        earliest_upper = @min(earliest_upper, clock.max_offset_ns);
    }
    return @as(i128, latest_lower) - @as(i128, earliest_upper) > cluster.live_clock_budget_ns;
}

fn aggregateWindow(endpoints: []const cluster.LiveEndpoint, anchor: cluster.LiveInterval, now_ns: u64) ?Aggregate {
    var window = Window.init(anchor);
    var outcomes: metrics.RequestOutcomes = .{};
    var qps: f64 = 0;
    var mb_s: f64 = 0;
    var latency: metrics.LatencyHistogram = .{};
    var latency_complete = true;
    for (endpoints, 0..) |node, i| {
        const sample = if (i == 0) anchor else blk: {
            if (freshSample(node.sample, node.sample_received_ns, now_ns)) |current| {
                if (window.add(current)) |next| {
                    window = next;
                    break :blk current;
                }
            }
            const previous = freshSample(node.previous_sample, node.previous_sample_received_ns, now_ns) orelse return null;
            window = window.add(previous) orelse return null;
            break :blk previous;
        };
        const counts = sample.outcomes.?;
        outcomes.success +|= counts.success;
        outcomes.non_2xx +|= counts.non_2xx;
        outcomes.failed +|= counts.failed;
        const seconds = @as(f64, @floatFromInt(sample.window_end_ns - sample.window_start_ns)) / 1e9;
        qps += @as(f64, @floatFromInt(sample.requests.?)) / seconds;
        mb_s += @as(f64, @floatFromInt(sample.bytes)) / seconds / (1024 * 1024);
        if (latency_complete) {
            if (sample.histogram) |*histogram| {
                if (histogram.count <= std.math.maxInt(i64) - latency.count and
                    (histogram.count > 0 or sample.requests.? == 0))
                {
                    latency.merge(histogram);
                } else {
                    latency_complete = false;
                }
            } else {
                latency_complete = false;
            }
        }
    }
    return .{
        .endpoint_count = endpoints.len,
        .window_start_ns = window.earliest_start,
        .window_end_ns = window.latest_end,
        .max_window_skew_ms = @as(f64, @floatFromInt(window.skew())) / 1e6,
        .qps = qps,
        .mb_s = mb_s,
        .outcomes = outcomes,
        .error_rate_pct = outcomes.errorRatePct(),
        .latency_sample_count = if (latency_complete) latency.count else null,
        .p50_ms = if (latency_complete and latency.count > 0) @as(f64, @floatFromInt(latency.percentile(50))) / 1e6 else null,
        .p99_ms = if (latency_complete and latency.count > 0) @as(f64, @floatFromInt(latency.percentile(99))) / 1e6 else null,
    };
}

test "live_aggregate: matches previous windows and pools counts, rejecting missing or stale data" {
    const sample: cluster.LiveInterval = .{
        .t_s = 1,
        .interval_s = 1,
        .qps = 20,
        .errors = 0,
        .bytes = 1024,
        .p99_ms = 10,
        .window_start_ns = 1_000_000_000,
        .window_end_ns = 2_000_000_000,
        .requests = 20,
        .outcomes = .{ .success = 20 },
    };
    var shifted = sample;
    shifted.window_start_ns += 20_000_000;
    shifted.window_end_ns += 20_000_000;
    shifted.requests = 5;
    shifted.outcomes = .{ .non_2xx = 5 };

    const now = 5_000_000_000;
    var nodes = [_]cluster.LiveEndpoint{
        .{ .index = 0, .host = "local", .bind_ip = "", .conns = 1, .state = .measuring, .sample = sample, .sample_received_ns = now, .selected_count = 2 },
        .{ .index = 1, .host = "agent", .bind_ip = "", .conns = 1, .state = .measuring, .previous_sample = shifted, .previous_sample_received_ns = now, .selected_count = 2 },
    };
    const summary = summarize(&nodes, now).?;
    try std.testing.expectEqual(@as(f64, 25), summary.qps);
    try std.testing.expectEqual(@as(?f64, 20), summary.error_rate_pct);
    try std.testing.expectEqual(@as(f64, 20), summary.max_window_skew_ms);
    try std.testing.expect(summary.p99_ms == null);
    nodes[1].clock_check = .{ .min_offset_ns = -400_000_000, .max_offset_ns = -390_000_000, .out_of_budget = true };
    try std.testing.expect(summarize(&nodes, now) == null);
    nodes[1].clock_check = .{ .min_offset_ns = -400_000_000, .max_offset_ns = -100_000_000, .out_of_budget = false };
    try std.testing.expect(summarize(&nodes, now) != null);
    nodes[0].clock_check = .{ .min_offset_ns = 90_000_000, .max_offset_ns = 100_000_000, .out_of_budget = false };
    try std.testing.expect(summarize(&nodes, now) == null);
    nodes[0].clock_check = null;
    nodes[1].clock_check = null;
    var fast: metrics.LatencyHistogram = .{};
    for (0..100) |_| fast.record(1_000_000);
    var slow: metrics.LatencyHistogram = .{};
    slow.record(50_000_000);
    nodes[0].sample.?.histogram = fast;
    try std.testing.expect(summarize(&nodes, now).?.p99_ms == null);
    nodes[1].previous_sample.?.histogram = slow;
    const merged = summarize(&nodes, now).?;
    try std.testing.expectEqual(@as(?u64, 101), merged.latency_sample_count);
    try std.testing.expect(merged.p50_ms.? < 2 and merged.p99_ms.? < 2);
    try std.testing.expect(summarize(nodes[0..1], now) == null);
    try std.testing.expect(summarize(&nodes, now + max_age_ns + 1) == null);
    nodes[1].previous_sample.?.window_end_ns += max_skew_ns;
    try std.testing.expect(summarize(&nodes, now) == null);
}
