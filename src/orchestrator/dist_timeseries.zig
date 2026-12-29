//! P7 D7.1: 分布式客户端逐秒时序采集。
//!
//! 通过现有 live 遥测链路（SSH `--live-stderr` 帧 / Agent `sample_page` 回填）
//! 在控制机汇总各节点逐秒样本；JSONL 输出附带 `node`/`node_index` 归属字段，
//! CSV 输出按窗口聚合并合并各节点计数（分位在无直方图时取节点最大值，避免伪造）。

const std = @import("std");
const cluster_types = @import("cluster_types.zig");
const timeseries = @import("../report/timeseries.zig");
const metrics = @import("../stats/metrics.zig");

pub const Sample = struct {
    node_index: usize,
    host: []u8,
    t_s: f64,
    interval_s: f64,
    qps: f64,
    requests: u64,
    errors: u64,
    bytes: u64,
    outcomes: metrics.RequestOutcomes,
    p50_ns: u64,
    p99_ns: u64,
    rss_kb: u64,
    fds: u64,
    window_start_ns: u64,
    window_end_ns: u64,
    step: ?usize = null,
    repeat: ?usize = null,
    histogram: ?*metrics.LatencyHistogram = null,
};

pub const WriteResult = struct {
    rows: usize = 0,
    nodes: usize = 0,
    duplicate_samples: usize = 0,
    write_errors: usize = 0,
};

pub const Collector = struct {
    allocator: std.mem.Allocator,
    capture_histogram: bool = false,
    mutex: std.atomic.Mutex = .unlocked,
    samples: std.ArrayListUnmanaged(Sample) = .empty,
    dropped: usize = 0,
    stage_step: ?usize = null,
    stage_repeat: ?usize = null,
    /// ladder/adaptive 多步场景：把各步 t_s 归一化为相对首个样本窗口的墙钟累计秒，
    /// 避免多步重置 t_s 造成 CSV 分组冲突。
    normalize_t_s: bool = false,
    first_window_start_ns: ?u64 = null,

    pub fn setStage(self: *Collector, step: ?usize, repeat: ?usize) void {
        self.lock();
        defer self.mutex.unlock();
        self.stage_step = step;
        self.stage_repeat = repeat;
    }

    fn lock(self: *Collector) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn init(allocator: std.mem.Allocator, capture_histogram: bool) Collector {
        return .{ .allocator = allocator, .capture_histogram = capture_histogram };
    }

    pub fn deinit(self: *Collector) void {
        for (self.samples.items) |*sample| {
            self.allocator.free(sample.host);
            if (sample.histogram) |hist| self.allocator.destroy(hist);
        }
        self.samples.deinit(self.allocator);
    }

    pub fn observer(self: *Collector) cluster_types.LiveObserver {
        return .{
            .ctx = self,
            .publish = onPublish,
            .backfill_agent_samples = true,
        };
    }

    fn onPublish(ctx: *anyopaque, endpoint: cluster_types.LiveEndpoint) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        const sample = endpoint.sample orelse return;
        self.lock();
        defer self.mutex.unlock();
        self.appendSample(endpoint.index, endpoint.host, sample) catch {
            self.dropped += 1;
        };
    }

    fn appendSample(
        self: *Collector,
        node_index: usize,
        host: []const u8,
        sample: cluster_types.LiveInterval,
    ) !void {
        const host_owned = try self.allocator.dupe(u8, host);
        errdefer self.allocator.free(host_owned);
        var histogram: ?*metrics.LatencyHistogram = null;
        if (self.capture_histogram) {
            if (sample.histogram) |hist| {
                const copy = try self.allocator.create(metrics.LatencyHistogram);
                copy.* = hist;
                histogram = copy;
            }
        }
        errdefer if (histogram) |hist| self.allocator.destroy(hist);

        var p50_ns: u64 = 0;
        var p99_ns: u64 = if (sample.p99_ms > 0) @intFromFloat(sample.p99_ms * 1_000_000.0) else 0;
        if (sample.histogram) |hist| {
            p50_ns = hist.percentile(50.0);
            p99_ns = hist.percentile(99.0);
        }
        const requests = sample.requests orelse @as(u64, @intFromFloat(@max(sample.qps * sample.interval_s, 0.0)));
        var outcomes = sample.outcomes orelse blk: {
            var value = metrics.RequestOutcomes{};
            value.success = requests;
            break :blk value;
        };
        if (sample.outcomes == null) outcomes.success = requests;
        var t_s = sample.t_s;
        if (self.normalize_t_s and sample.window_start_ns != 0 and sample.window_end_ns != 0) {
            if (self.first_window_start_ns == null) self.first_window_start_ns = sample.window_start_ns;
            const origin = self.first_window_start_ns.?;
            if (sample.window_end_ns >= origin) {
                t_s = @as(f64, @floatFromInt(sample.window_end_ns - origin)) / 1_000_000_000.0;
            }
        }
        try self.samples.append(self.allocator, .{
            .node_index = node_index,
            .host = host_owned,
            .t_s = t_s,
            .interval_s = sample.interval_s,
            .qps = sample.qps,
            .requests = requests,
            .errors = sample.errors,
            .bytes = sample.bytes,
            .outcomes = outcomes,
            .p50_ns = p50_ns,
            .p99_ns = p99_ns,
            .rss_kb = sample.rss_kb orelse 0,
            .fds = sample.fds orelse 0,
            .window_start_ns = sample.window_start_ns,
            .window_end_ns = sample.window_end_ns,
            .step = self.stage_step,
            .repeat = self.stage_repeat,
            .histogram = histogram,
        });
    }

    fn sampleBeforeTime(_: void, a: Sample, b: Sample) bool {
        if (a.t_s != b.t_s) return a.t_s < b.t_s;
        if (a.node_index != b.node_index) return a.node_index < b.node_index;
        if (a.window_start_ns != b.window_start_ns) return a.window_start_ns < b.window_start_ns;
        return a.window_end_ns < b.window_end_ns;
    }

    fn sampleBeforeNode(_: void, a: Sample, b: Sample) bool {
        if (a.node_index != b.node_index) return a.node_index < b.node_index;
        if (a.window_start_ns != b.window_start_ns) return a.window_start_ns < b.window_start_ns;
        if (a.window_end_ns != b.window_end_ns) return a.window_end_ns < b.window_end_ns;
        return a.t_s < b.t_s;
    }

    fn sameWindow(a: Sample, b: Sample) bool {
        if (a.node_index != b.node_index or a.window_start_ns != b.window_start_ns or a.window_end_ns != b.window_end_ns) return false;
        if (a.window_start_ns != 0 or a.window_end_ns != 0) return true;
        const a_key: i64 = @intFromFloat(a.t_s * 1000.0);
        const b_key: i64 = @intFromFloat(b.t_s * 1000.0);
        return a_key == b_key;
    }

    fn rowFromSample(sample: *const Sample) timeseries.Row {
        return .{
            .t_s = sample.t_s,
            .interval_s = sample.interval_s,
            .window_start_ns = sample.window_start_ns,
            .window_end_ns = sample.window_end_ns,
            .qps = sample.qps,
            .requests = sample.requests,
            .errors = sample.errors,
            .outcomes = sample.outcomes,
            .bytes = sample.bytes,
            .p50_ns = sample.p50_ns,
            .p99_ns = sample.p99_ns,
            .rss_kb = sample.rss_kb,
            .fds = sample.fds,
            .node = sample.host,
            .node_index = sample.node_index,
            .step = sample.step,
            .repeat = sample.repeat,
        };
    }

    pub fn writeToFile(self: *Collector, path: []const u8, include_histogram: bool) !WriteResult {
        var result = WriteResult{};
        var sink = try timeseries.Sink.open(self.allocator, path);
        defer sink.close();
        self.lock();
        defer self.mutex.unlock();
        std.mem.sort(Sample, self.samples.items, {}, sampleBeforeTime);

        // 先按时间排序并就地去除同一节点/窗口的重复发布样本。
        var write_idx: usize = 0;
        var have_last = false;
        var last: Sample = undefined;
        for (self.samples.items) |sample| {
            if (have_last and sameWindow(last, sample)) {
                result.duplicate_samples += 1;
                self.allocator.free(sample.host);
                if (sample.histogram) |hist| self.allocator.destroy(hist);
                continue;
            }
            self.samples.items[write_idx] = sample;
            write_idx += 1;
            last = sample;
            have_last = true;
        }
        self.samples.items.len = write_idx;

        var seen_nodes: [128]usize = undefined;
        var seen_count: usize = 0;
        for (self.samples.items) |sample| {
            var found = false;
            for (seen_nodes[0..seen_count]) |node| {
                if (node == sample.node_index) {
                    found = true;
                    break;
                }
            }
            if (!found and seen_count < seen_nodes.len) {
                seen_nodes[seen_count] = sample.node_index;
                seen_count += 1;
            }
        }
        result.nodes = seen_count;

        switch (sink.format) {
            .jsonl => {
                std.mem.sort(Sample, self.samples.items, {}, sampleBeforeNode);
                for (self.samples.items) |*sample| {
                    const row = rowFromSample(sample);
                    if (include_histogram and sample.histogram != null) {
                        sink.emitHistogram(row, sample.histogram.?);
                    } else {
                        sink.emit(row);
                    }
                }
            },
            .csv => {
                var index: usize = 0;
                while (index < self.samples.items.len) {
                    const anchor = self.samples.items[index];
                    const anchor_key = if (anchor.interval_s > 0)
                        @as(i64, @intFromFloat(@round(anchor.t_s / anchor.interval_s)))
                    else
                        0;
                    var group_end = index + 1;
                    while (group_end < self.samples.items.len) : (group_end += 1) {
                        const candidate = self.samples.items[group_end];
                        const key = if (candidate.interval_s > 0)
                            @as(i64, @intFromFloat(@round(candidate.t_s / candidate.interval_s)))
                        else
                            0;
                        if (key != anchor_key) break;
                    }
                    var merged = metrics.LatencyHistogram{};
                    var have_hist = false;
                    var row = timeseries.Row{
                        .t_s = anchor.t_s,
                        .interval_s = anchor.interval_s,
                        .window_start_ns = anchor.window_start_ns,
                        .window_end_ns = anchor.window_end_ns,
                        .p99_ns = 0,
                    };
                    for (self.samples.items[index..group_end]) |*sample| {
                        row.qps += sample.qps;
                        row.requests += sample.requests;
                        row.errors += sample.errors;
                        row.bytes += sample.bytes;
                        row.outcomes.success += sample.outcomes.success;
                        row.outcomes.non_2xx += sample.outcomes.non_2xx;
                        row.outcomes.failed += sample.outcomes.failed;
                        row.p99_ns = @max(row.p99_ns, sample.p99_ns);
                        row.p50_ns = @max(row.p50_ns, sample.p50_ns);
                        row.rss_kb = @max(row.rss_kb, sample.rss_kb);
                        row.fds += sample.fds;
                        row.window_start_ns = @min(row.window_start_ns, sample.window_start_ns);
                        row.window_end_ns = @max(row.window_end_ns, sample.window_end_ns);
                        if (sample.histogram) |hist| {
                            if (!have_hist) {
                                merged = hist.*;
                                have_hist = true;
                            } else {
                                merged.merge(hist);
                            }
                        }
                    }
                    if (have_hist) {
                        row.p50_ns = merged.percentile(50.0);
                        row.p99_ns = merged.percentile(99.0);
                    }
                    sink.emit(row);
                    index = group_end;
                }
            },
        }
        result.rows = sink.rows;
        result.write_errors = sink.write_errors;
        return result;
    }
};

test "dist_timeseries: captures per-node jsonl samples and dedupes repeated windows" {
    const allocator = std.testing.allocator;
    var collector = Collector.init(allocator, false);
    defer collector.deinit();
    const observer = collector.observer();
    try std.testing.expect(observer.backfill_agent_samples);
    const hist = metrics.LatencyHistogram{};
    observer.publish(observer.ctx, .{
        .index = 1,
        .host = "192.168.2.31",
        .bind_ip = "192.168.2.31",
        .conns = 100,
        .state = .measuring,
        .sample = .{
            .t_s = 1.0,
            .interval_s = 1.0,
            .qps = 100.0,
            .errors = 0,
            .bytes = 1000,
            .p99_ms = 2.0,
            .requests = 100,
            .window_start_ns = 1000,
            .window_end_ns = 2000,
            .outcomes = .{ .success = 100 },
            .histogram = hist,
        },
    });
    observer.publish(observer.ctx, .{
        .index = 0,
        .host = "192.168.2.32",
        .bind_ip = "192.168.2.32",
        .conns = 100,
        .state = .measuring,
        .sample = .{
            .t_s = 1.0,
            .interval_s = 1.0,
            .qps = 200.0,
            .errors = 1,
            .bytes = 2000,
            .p99_ms = 3.0,
            .requests = 200,
            .window_start_ns = 1000,
            .window_end_ns = 2000,
            .outcomes = .{ .success = 199, .non_2xx = 1 },
        },
    });
    // 重复发布同一节点/窗口（Agent 状态轮询或重复遥测帧）必须去重。
    observer.publish(observer.ctx, .{
        .index = 1,
        .host = "192.168.2.31",
        .bind_ip = "192.168.2.31",
        .conns = 100,
        .state = .measuring,
        .sample = .{
            .t_s = 1.0,
            .interval_s = 1.0,
            .qps = 100.0,
            .errors = 0,
            .bytes = 1000,
            .p99_ms = 2.0,
            .requests = 100,
            .window_start_ns = 1000,
            .window_end_ns = 2000,
            .outcomes = .{ .success = 100 },
        },
    });
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/zlbench-dist-ts-{d}.jsonl", .{@import("../stats/time.zig").nanoTimestamp()});
    defer std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), path) catch {
        @import("../swallowed.zig").note(.temp_cleanup);
    };
    const result = try collector.writeToFile(path, false);
    try std.testing.expectEqual(@as(usize, 2), result.rows);
    try std.testing.expectEqual(@as(usize, 2), result.nodes);
    try std.testing.expectEqual(@as(usize, 1), result.duplicate_samples);
    const text = try std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), path, allocator, .limited(8192));
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"node\":\"192.168.2.31\",\"node_index\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"node\":\"192.168.2.32\",\"node_index\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"requests\":200") != null);
}

test "dist_timeseries: multi-step stages carry step fields and normalized wall time" {
    const allocator = std.testing.allocator;
    var collector = Collector.init(allocator, false);
    defer collector.deinit();
    collector.normalize_t_s = true;
    const observer = collector.observer();
    collector.setStage(1, null);
    observer.publish(observer.ctx, .{
        .index = 0,
        .host = "10.0.0.1",
        .bind_ip = "10.0.0.1",
        .conns = 10,
        .state = .measuring,
        .sample = .{
            .t_s = 1.0,
            .interval_s = 1.0,
            .qps = 10.0,
            .errors = 0,
            .bytes = 10,
            .p99_ms = 1.0,
            .requests = 10,
            .window_start_ns = 1_000_000_000,
            .window_end_ns = 2_000_000_000,
            .outcomes = .{ .success = 10 },
        },
    });
    collector.setStage(2, 1);
    observer.publish(observer.ctx, .{
        .index = 0,
        .host = "10.0.0.1",
        .bind_ip = "10.0.0.1",
        .conns = 10,
        .state = .measuring,
        .sample = .{
            .t_s = 1.0,
            .interval_s = 1.0,
            .qps = 20.0,
            .errors = 0,
            .bytes = 20,
            .p99_ms = 2.0,
            .requests = 20,
            .window_start_ns = 4_000_000_000,
            .window_end_ns = 5_000_000_000,
            .outcomes = .{ .success = 20 },
        },
    });
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/zlbench-dist-stage-{d}.jsonl", .{@import("../stats/time.zig").nanoTimestamp()});
    defer std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), path) catch {
        @import("../swallowed.zig").note(.temp_cleanup);
    };
    const result = try collector.writeToFile(path, false);
    try std.testing.expectEqual(@as(usize, 2), result.rows);
    const text = try std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), path, allocator, .limited(8192));
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"step\":1}") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"step\":2,\"repeat\":1}") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"t_s\":4.00") != null);
}

test "dist_timeseries: csv aggregates aligned node windows" {
    const allocator = std.testing.allocator;
    var collector = Collector.init(allocator, false);
    defer collector.deinit();
    const observer = collector.observer();
    for ([_]struct { index: usize, host: []const u8, requests: u64, qps: f64 }{
        .{ .index = 0, .host = "10.0.0.1", .requests = 100, .qps = 100.0 },
        .{ .index = 1, .host = "10.0.0.2", .requests = 200, .qps = 200.0 },
    }) |item| {
        observer.publish(observer.ctx, .{
            .index = item.index,
            .host = item.host,
            .bind_ip = item.host,
            .conns = 100,
            .state = .measuring,
            .sample = .{
                .t_s = 1.0,
                .interval_s = 1.0,
                .qps = item.qps,
                .errors = 0,
                .bytes = item.requests,
                .p99_ms = 2.0,
                .requests = item.requests,
                .window_start_ns = 1000,
                .window_end_ns = 2000,
                .outcomes = .{ .success = item.requests },
            },
        });
    }
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/zlbench-dist-ts-{d}.csv", .{@import("../stats/time.zig").nanoTimestamp()});
    defer std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), path) catch {
        @import("../swallowed.zig").note(.temp_cleanup);
    };
    const result = try collector.writeToFile(path, false);
    try std.testing.expectEqual(@as(usize, 1), result.rows);
    const text = try std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), path, allocator, .limited(4096));
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\n1.00,1.00,300.0,300,0,300,") != null);
}
