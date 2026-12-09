//! WebUI 长稳报告：趋势汇总与判定。
const std = @import("std");
const cluster = @import("../orchestrator/cluster.zig");
const Window = @import("live_aggregate.zig").Window;
const SampleLoss = @import("../report/timeseries.zig").SampleLoss;
const metrics = @import("../stats/metrics.zig");

const series_limit = 128;
const pending_sample_limit = 256;
const full_trend_limit = 32;
pub const Verdict = enum { PASS, FAIL, INCOMPLETE };

pub const Settings = struct {
    interval_s: f64,
    min_qps: f64,
    endpoint_min_qps: f64 = 0,
    max_error_rate: f64,
    max_rss_growth_pct: f64,
};

const Failure = struct {
    elapsed_s: f64,
    reason: enum { interval_qps, interval_error_rate, rss_growth },
};

const Accumulated = struct {
    seconds: f64 = 0,
    requests: u64 = 0,
    outcomes: metrics.RequestOutcomes = .{},
    peak_rss_kb: ?u64 = null,
    peak_fds: ?u64 = null,
};

const Point = struct {
    endpoint: usize,
    elapsed_s: f64,
    interval_s: f64,
    qps: f64,
    error_rate_pct: ?f64,
    rss_kb: ?u64,
    fds: ?u64,
    evaluated: bool,
};

const TrendBucket = struct {
    first_s: f64,
    last_s: f64,
    min_qps: f64,
    peak_rss_kb: ?u64,
    peak_fds: ?u64,
    window_count: usize = 1,

    fn merge(left: TrendBucket, right: TrendBucket) TrendBucket {
        return .{
            .first_s = left.first_s,
            .last_s = right.last_s,
            .min_qps = @min(left.min_qps, right.min_qps),
            .peak_rss_kb = maxOptional(left.peak_rss_kb, right.peak_rss_kb),
            .peak_fds = maxOptional(left.peak_fds, right.peak_fds),
            .window_count = left.window_count + right.window_count,
        };
    }
};

fn maxOptional(a: ?u64, b: ?u64) ?u64 {
    if (a) |value| return @max(value, b orelse value);
    return b;
}

const FullTrend = struct {
    items: [full_trend_limit]TrendBucket = undefined,
    count: usize = 0,
    bucket_size: usize = 1,

    fn add(self: *FullTrend, point: Point, peak_rss_kb: ?u64, peak_fds: ?u64) void {
        const bucket: TrendBucket = .{
            .first_s = @max(0, point.elapsed_s - point.interval_s),
            .last_s = point.elapsed_s,
            .min_qps = point.qps,
            .peak_rss_kb = peak_rss_kb,
            .peak_fds = peak_fds,
        };
        if (self.count != 0 and self.items[self.count - 1].window_count < self.bucket_size) {
            self.items[self.count - 1] = self.items[self.count - 1].merge(bucket);
            return;
        }
        if (self.count == self.items.len) {
            for (0..self.items.len / 2) |i| {
                self.items[i] = self.items[i * 2].merge(self.items[i * 2 + 1]);
            }
            self.count /= 2;
            self.bucket_size *= 2;
        }
        self.items[self.count] = bucket;
        self.count += 1;
    }
};

const WindowSample = struct {
    start_ns: u64,
    end_ns: u64,
    elapsed_s: f64,
    qps: f64,
};

const ClusterWindow = struct {
    seconds: f64 = 0,
    weighted_qps: f64 = 0,
    elapsed_s: f64 = 0,
};

const Endpoint = struct {
    index: usize,
    host: []const u8,
    source: []const u8,
    last_elapsed_s: f64 = 0,
    last_window_end_ns: u64 = 0,
    first_rss_kb: ?u64 = null,
    last_rss_kb: ?u64 = null,
    peak_rss_kb: ?u64 = null,
    first_fds: ?u64 = null,
    last_fds: ?u64 = null,
    peak_fds: ?u64 = null,
    intervals: usize = 0,
    gaps: usize = 0,
    incomplete: bool = false,
    sample_loss: ?SampleLoss = null,
    full_trend: FullTrend = .{},
    first_failure: ?Failure = null,
    pending: Accumulated = .{},
    samples: std.ArrayListUnmanaged(WindowSample) = .empty,

    pub fn jsonStringify(self: *const Endpoint, writer: anytype) !void {
        try writer.write(.{
            .index = self.index,
            .host = self.host,
            .source = self.source,
            .first_rss_kb = self.first_rss_kb,
            .last_rss_kb = self.last_rss_kb,
            .peak_rss_kb = self.peak_rss_kb,
            .first_fds = self.first_fds,
            .last_fds = self.last_fds,
            .peak_fds = self.peak_fds,
            .intervals = self.intervals,
            .gaps = self.gaps,
            .incomplete = self.incomplete,
            .sample_loss = self.sample_loss,
            .full_trend = self.full_trend.items[0..self.full_trend.count],
            .first_failure = self.first_failure,
        });
    }

    fn noteFailure(self: *Endpoint, failure: Failure) void {
        if (self.first_failure == null or failure.elapsed_s < self.first_failure.?.elapsed_s) self.first_failure = failure;
    }
};

pub const Tracker = struct {
    settings: Settings,
    expected_endpoints: usize = 1,
    cluster_pending: ClusterWindow = .{},
    cluster_intervals: usize = 0,
    cluster_first_failure: ?Failure = null,
    cluster_last_end_ns: u64 = 0,
    endpoints: std.ArrayListUnmanaged(Endpoint) = .empty,
    series: [series_limit]Point = undefined,
    points_seen: usize = 0,
    incomplete: bool = false,
    verdict: ?Verdict = null,

    pub fn deinit(self: *Tracker, allocator: std.mem.Allocator) void {
        for (self.endpoints.items) |*endpoint| endpoint.samples.deinit(allocator);
        self.endpoints.deinit(allocator);
    }

    pub fn noteObservationFailure(self: *Tracker) void {
        self.incomplete = true;
    }

    pub fn noteSampleLoss(self: *Tracker, index: usize, loss: SampleLoss) void {
        self.incomplete = true;
        for (self.endpoints.items) |*endpoint| {
            if (endpoint.index != index) continue;
            endpoint.sample_loss = loss;
            endpoint.incomplete = true;
            break;
        }
    }

    pub fn observe(self: *Tracker, allocator: std.mem.Allocator, index: usize, host: []const u8, source: []const u8, sample: ?cluster.LiveInterval) !void {
        const node = for (self.endpoints.items) |*endpoint| {
            if (endpoint.index == index) break endpoint;
        } else blk: {
            const entry = try self.endpoints.addOne(allocator);
            entry.* = .{ .index = index, .host = host, .source = source };
            break :blk entry;
        };
        const row = sample orelse return;
        const counts = row.outcomes orelse return;
        const requests = row.requests orelse return;
        if (row.t_s <= node.last_elapsed_s or row.window_start_ns == 0 or row.window_end_ns <= row.window_start_ns) return;
        if (node.last_window_end_ns != 0 and node.last_window_end_ns != row.window_start_ns) {
            node.gaps += 1;
            self.flush(node, false);
        }
        const seconds = @as(f64, @floatFromInt(row.window_end_ns - row.window_start_ns)) / 1e9;
        if (node.last_window_end_ns == 0 and row.t_s > seconds + 0.025) node.gaps += 1;
        if (row.rss_kb == null or row.fds == null) node.incomplete = true;
        node.last_elapsed_s = row.t_s;
        node.last_window_end_ns = row.window_end_ns;
        node.pending.seconds += seconds;
        node.pending.requests +|= requests;
        node.pending.peak_rss_kb = maxOptional(node.pending.peak_rss_kb, row.rss_kb);
        node.pending.peak_fds = maxOptional(node.pending.peak_fds, row.fds);
        node.pending.outcomes.success +|= counts.success;
        node.pending.outcomes.non_2xx +|= counts.non_2xx;
        node.pending.outcomes.failed +|= counts.failed;

        node.last_rss_kb = row.rss_kb;
        node.last_fds = row.fds;
        if (row.rss_kb) |rss| {
            if (node.first_rss_kb == null) node.first_rss_kb = rss;
            node.peak_rss_kb = @max(node.peak_rss_kb orelse 0, rss);
            if (self.settings.max_rss_growth_pct > 0 and node.first_rss_kb.? > 0) {
                const first: f64 = @floatFromInt(node.first_rss_kb.?);
                const growth = 100 * @as(f64, @floatFromInt(rss -| node.first_rss_kb.?)) / first;
                if (growth > self.settings.max_rss_growth_pct) node.noteFailure(.{ .elapsed_s = row.t_s, .reason = .rss_growth });
            }
        }
        if (row.fds) |fds| {
            if (node.first_fds == null) node.first_fds = fds;
            node.peak_fds = @max(node.peak_fds orelse 0, fds);
        }
        if (windowReady(node.pending.seconds, self.settings.interval_s)) self.flush(node, true);
        if (self.expected_endpoints > 1) {
            if (node.samples.items.len == pending_sample_limit) {
                _ = node.samples.orderedRemove(0);
                self.noteClusterGap();
            }
            try node.samples.append(allocator, .{
                .start_ns = row.window_start_ns,
                .end_ns = row.window_end_ns,
                .elapsed_s = row.t_s,
                .qps = @as(f64, @floatFromInt(requests)) / seconds,
            });
            self.matchClusterWindows();
        }
    }

    fn windowReady(seconds: f64, configured_s: f64) bool {
        return seconds + 0.001 >= configured_s;
    }

    fn noteClusterGap(self: *Tracker) void {
        self.incomplete = true;
        self.cluster_pending = .{};
        self.cluster_last_end_ns = 0;
    }

    fn matchClusterWindows(self: *Tracker) void {
        if (self.endpoints.items.len != self.expected_endpoints) return;
        while (true) {
            var window: ?Window = null;
            var oldest: usize = 0;
            var aligned = true;
            var qps: f64 = 0;
            var elapsed_s: f64 = 0;
            for (self.endpoints.items, 0..) |endpoint, i| {
                if (endpoint.samples.items.len == 0) return;
                const sample = endpoint.samples.items[0];
                if (sample.end_ns < self.endpoints.items[oldest].samples.items[0].end_ns) oldest = i;
                if (window) |current| {
                    if (current.addBounds(sample.start_ns, sample.end_ns)) |next| {
                        window = next;
                    } else {
                        aligned = false;
                    }
                } else {
                    window = Window.fromBounds(sample.start_ns, sample.end_ns);
                }
                qps += sample.qps;
                elapsed_s = @max(elapsed_s, sample.elapsed_s);
            }
            if (!aligned) {
                _ = self.endpoints.items[oldest].samples.orderedRemove(0);
                self.noteClusterGap();
                continue;
            }
            for (self.endpoints.items) |*endpoint| _ = endpoint.samples.orderedRemove(0);
            const bounds = window.?;
            if (self.cluster_last_end_ns != 0 and bounds.earliest_start != self.cluster_last_end_ns) self.noteClusterGap();
            self.cluster_last_end_ns = bounds.earliest_end;
            const seconds = @as(f64, @floatFromInt(bounds.shortest_ns)) / 1e9;
            self.cluster_pending.seconds += seconds;
            self.cluster_pending.weighted_qps += qps * seconds;
            self.cluster_pending.elapsed_s = elapsed_s;
            if (windowReady(self.cluster_pending.seconds, self.settings.interval_s)) self.flushCluster();
        }
    }

    fn flushCluster(self: *Tracker) void {
        const window = self.cluster_pending;
        if (window.seconds == 0) return;
        self.cluster_intervals += 1;
        if (self.cluster_first_failure == null and window.weighted_qps / window.seconds < self.settings.min_qps) {
            self.cluster_first_failure = .{ .elapsed_s = window.elapsed_s, .reason = .interval_qps };
        }
        self.cluster_pending = .{};
    }

    fn flush(self: *Tracker, node: *Endpoint, judge: bool) void {
        const interval = node.pending;
        if (interval.seconds == 0) return;
        const qps = @as(f64, @floatFromInt(interval.requests)) / interval.seconds;
        const error_rate = interval.outcomes.errorRatePct();
        if (judge) {
            node.intervals += 1;
            const min_qps = if (self.expected_endpoints == 1)
                @max(self.settings.min_qps, self.settings.endpoint_min_qps)
            else
                self.settings.endpoint_min_qps;
            if (qps < min_qps) node.noteFailure(.{ .elapsed_s = node.last_elapsed_s, .reason = .interval_qps });
            if (error_rate) |rate| {
                if (rate > self.settings.max_error_rate) node.noteFailure(.{ .elapsed_s = node.last_elapsed_s, .reason = .interval_error_rate });
            }
        }
        const point: Point = .{
            .endpoint = node.index,
            .elapsed_s = node.last_elapsed_s,
            .interval_s = interval.seconds,
            .qps = qps,
            .error_rate_pct = error_rate,
            .rss_kb = node.last_rss_kb,
            .fds = node.last_fds,
            .evaluated = judge,
        };
        self.series[self.points_seen % series_limit] = point;
        node.full_trend.add(point, interval.peak_rss_kb, interval.peak_fds);
        self.points_seen += 1;
        node.pending = .{};
    }

    pub fn finish(self: *Tracker, duration_s: ?f64) Verdict {
        var failed = false;
        var cluster_complete = self.endpoints.items.len == self.expected_endpoints;
        if (!cluster_complete) self.incomplete = true;
        for (self.endpoints.items) |*endpoint| {
            const reached_end = if (duration_s) |duration| endpoint.last_elapsed_s + 0.025 >= duration else false;
            self.flush(endpoint, reached_end);
            cluster_complete = cluster_complete and reached_end and endpoint.samples.items.len == 0;
            endpoint.incomplete = endpoint.incomplete or !reached_end or endpoint.gaps > 0 or endpoint.intervals == 0;
            self.incomplete = self.incomplete or endpoint.incomplete;
            failed = failed or endpoint.first_failure != null;
        }
        if (self.expected_endpoints > 1) {
            if (cluster_complete) self.flushCluster();
            self.incomplete = self.incomplete or !cluster_complete or self.cluster_intervals == 0;
            failed = failed or self.cluster_first_failure != null;
        }
        const verdict: Verdict = if (failed) .FAIL else if (self.incomplete) .INCOMPLETE else .PASS;
        self.verdict = verdict;
        return verdict;
    }

    pub fn toJson(self: *const Tracker, allocator: std.mem.Allocator) ![]u8 {
        const count = @min(self.points_seen, series_limit);
        var ordered: [series_limit]Point = undefined;
        for (ordered[0..count], 0..) |*point, i| point.* = self.series[(self.points_seen - count + i) % series_limit];
        return std.json.Stringify.valueAlloc(allocator, .{
            .settings = self.settings,
            .endpoints = self.endpoints.items,
            .cluster_intervals = self.cluster_intervals,
            .cluster_first_failure = self.cluster_first_failure,
            .trend = ordered[0..count],
            .trend_truncated = self.points_seen > count,
            .incomplete = self.incomplete,
            .verdict = self.verdict,
        }, .{});
    }
};

test "soak_report: gaps remain visible and resource breaches record their first interval" {
    const allocator = std.testing.allocator;
    var tracker: Tracker = .{ .settings = .{
        .interval_s = 2,
        .min_qps = 10,
        .max_error_rate = 5,
        .max_rss_growth_pct = 20,
    } };
    defer tracker.deinit(allocator);
    const sample: cluster.LiveInterval = .{
        .t_s = 1,
        .interval_s = 1,
        .qps = 20,
        .errors = 0,
        .bytes = 0,
        .p99_ms = 1,
        .requests = 20,
        .outcomes = .{ .success = 20 },
        .window_start_ns = 1_000_000_000,
        .window_end_ns = 2_000_000_000,
        .rss_kb = 100,
        .fds = 5,
    };
    try tracker.observe(allocator, 0, "local", "", sample);
    try tracker.observe(allocator, 0, "local", "", sample);
    var row = sample;
    row.t_s = 2;
    row.window_start_ns = sample.window_end_ns;
    row.window_end_ns += 1_000_000_000;
    row.rss_kb = 125;
    row.fds = 9;
    try tracker.observe(allocator, 0, "local", "", row);
    row.t_s = 4;
    row.window_start_ns += 2_000_000_000;
    row.window_end_ns += 2_000_000_000;
    row.fds = 6;
    try tracker.observe(allocator, 0, "local", "", row);
    try std.testing.expectEqual(Verdict.FAIL, tracker.finish(5));
    const endpoint = tracker.endpoints.items[0];
    try std.testing.expectEqual(@as(usize, 1), endpoint.intervals);
    try std.testing.expectEqual(@as(usize, 1), endpoint.gaps);
    try std.testing.expectEqual(@as(?u64, 9), endpoint.peak_fds);
    try std.testing.expectEqual(@as(?u64, 6), endpoint.last_fds);
    try std.testing.expectEqual(@as(f64, 2), endpoint.first_failure.?.elapsed_s);
    try std.testing.expect(endpoint.first_failure.?.reason == .rss_growth);
    try std.testing.expect(tracker.incomplete);
    try std.testing.expect(!tracker.series[1].evaluated);
}

test "soak_report: final coverage is required for a PASS" {
    var tracker: Tracker = .{ .settings = .{
        .interval_s = 1,
        .min_qps = 0,
        .max_error_rate = 100,
        .max_rss_growth_pct = 0,
    } };
    try std.testing.expectEqual(Verdict.INCOMPLETE, tracker.finish(1));
}

test "soak_report: cluster QPS uses complete aligned samples and an independent endpoint threshold" {
    const Case = struct {
        second_requests: ?u64,
        endpoint_min_qps: f64 = 0,
        expected: Verdict,
    };
    for ([_]Case{
        .{ .second_requests = 60, .expected = .PASS },
        .{ .second_requests = 30, .expected = .FAIL },
        .{ .second_requests = 60, .endpoint_min_qps = 65, .expected = .FAIL },
        .{ .second_requests = null, .expected = .INCOMPLETE },
    }) |scenario| {
        const allocator = std.testing.allocator;
        var tracker: Tracker = .{
            .settings = .{
                .interval_s = 1,
                .min_qps = 100,
                .endpoint_min_qps = scenario.endpoint_min_qps,
                .max_error_rate = 5,
                .max_rss_growth_pct = 0,
            },
            .expected_endpoints = 2,
        };
        defer tracker.deinit(allocator);
        var row: cluster.LiveInterval = .{
            .t_s = 1,
            .interval_s = 1,
            .qps = 60,
            .errors = 0,
            .bytes = 0,
            .p99_ms = 0,
            .requests = 60,
            .outcomes = .{ .success = 60 },
            .window_start_ns = 1_000_000_000,
            .window_end_ns = 2_000_000_000,
            .rss_kb = 100,
            .fds = 5,
        };
        try tracker.observe(allocator, 0, "local", "", row);
        if (scenario.second_requests) |requests| {
            row.requests = requests;
            row.outcomes = .{ .success = requests };
            row.window_start_ns += 20_000_000;
            row.window_end_ns += 20_000_000;
            try tracker.observe(allocator, 1, "agent", "", row);
        } else {
            try tracker.observe(allocator, 1, "agent", "", null);
        }
        try std.testing.expectEqual(scenario.expected, tracker.finish(1));
    }
}

test "soak_report: coarsened history retains the earliest window and peaks after detail eviction" {
    const allocator = std.testing.allocator;
    var tracker: Tracker = .{ .settings = .{
        .interval_s = 1,
        .min_qps = 0,
        .max_error_rate = 100,
        .max_rss_growth_pct = 0,
    } };
    defer tracker.deinit(allocator);
    for (0..200) |i| {
        const requests: u64 = if (i == 0) 1 else 10;
        try tracker.observe(allocator, 0, "local", "", .{
            .t_s = @floatFromInt(i + 1),
            .interval_s = 1,
            .qps = @floatFromInt(requests),
            .errors = 0,
            .bytes = 0,
            .p99_ms = 0,
            .requests = requests,
            .outcomes = .{ .success = requests },
            .window_start_ns = (i + 1) * std.time.ns_per_s,
            .window_end_ns = (i + 2) * std.time.ns_per_s,
            .rss_kb = if (i == 0) 600 else 100,
            .fds = if (i == 0) 60 else 5,
        });
    }
    try std.testing.expectEqual(Verdict.PASS, tracker.finish(200));
    const trend = &tracker.endpoints.items[0].full_trend;
    try std.testing.expectEqual(@as(f64, 0), trend.items[0].first_s);
    try std.testing.expectEqual(@as(f64, 1), trend.items[0].min_qps);
    try std.testing.expectEqual(@as(?u64, 600), trend.items[0].peak_rss_kb);
    try std.testing.expectEqual(@as(?u64, 60), trend.items[0].peak_fds);
    try std.testing.expectEqual(@as(f64, 200), trend.items[trend.count - 1].last_s);
    var windows: usize = 0;
    for (trend.items[0..trend.count]) |bucket| windows += bucket.window_count;
    try std.testing.expectEqual(@as(usize, 200), windows);
}
