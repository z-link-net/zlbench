//! P7 D7.1: 客户端逐秒窗口与服务端 per-App 采样 JSONL 的墙钟配对导出。
//!
//! 服务端 JSONL 为周期快照（累计计数器），客户端 JSONL 每行带 `window_start_ns`/
//! `window_end_ns`。配对按 REALTIME 墙钟在窗口边界对累计计数器做线性插值，得到
//! 严格归属于 [window_start_ns, window_end_ns] 的增量；窗口覆盖不足或计数器回退
//! 时显式标记/丢弃，不伪造配对数据。

const std = @import("std");
const server_sample = @import("../stats/server_sample.zig");

const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
});

pub const ClientWindow = struct {
    window_start_ns: u64 = 0,
    window_end_ns: u64 = 0,
    t_s: f64 = 0,
    qps: f64 = 0,
    p99_ms: f64 = 0,
    success_qps: f64 = 0,
    error_qps: f64 = 0,
};

const ClientJsonRow = struct {
    window_start_ns: u64 = 0,
    window_end_ns: u64 = 0,
    t_s: f64 = 0,
    qps: f64 = 0,
    p99_ms: f64 = 0,
    success_qps: f64 = 0,
    error_qps: f64 = 0,
};

const ServerPoint = struct {
    time_ns: u64,
    sample: server_sample.Sample,
};

pub const ExportResult = struct {
    windows: usize = 0,
    paired_windows: usize = 0,
    unpaired_windows: usize = 0,
    apps_emitted: usize = 0,
    dropped_apps: usize = 0,
    skipped_client_rows: usize = 0,
    skipped_server_rows: usize = 0,
};

const AppKey = struct {
    app_id: u32,
    runtime_slot: u32,
    generation: u64,

    fn same(self: AppKey, other: AppKey) bool {
        return self.app_id == other.app_id and
            self.runtime_slot == other.runtime_slot and
            self.generation == other.generation;
    }
};

const Counters = struct {
    direct_tx_consumed: u64 = 0,
    direct_tx_bytes: u64 = 0,
    direct_tx_dropped: u64 = 0,
    direct_tx_retries: u64 = 0,
    direct_tx_budget_yields: u64 = 0,
    direct_tx_pending_full: u64 = 0,
    direct_tx_pending_max: u64 = 0,
    direct_tx_lane_age_ns_sum: u64 = 0,
    direct_tx_lane_age_ns_max: u64 = 0,
    direct_tx_send_ns_sum: u64 = 0,
    direct_tx_send_ns_max: u64 = 0,
    rx_buf_cache_local_hits: u64 = 0,
    rx_buf_cache_refill_starvation: u64 = 0,
    rx_buf_cache_remote_return_batches: u64 = 0,
    rx_buf_cache_remote_return_buffers: u64 = 0,
    rx_buf_cache_occupancy_max: u64 = 0,
    worker_tx_ns: u64 = 0,
};

fn keyOf(app: *const server_sample.AppSample) AppKey {
    return .{
        .app_id = app.app_id,
        .runtime_slot = app.runtime_slot,
        .generation = app.generation,
    };
}

fn findApp(sample: *const server_sample.Sample, key: AppKey) ?*const server_sample.AppSample {
    for (sample.apps) |*app| {
        if (key.same(keyOf(app))) return app;
    }
    return null;
}

fn countersOf(app: *const server_sample.AppSample) Counters {
    return .{
        .direct_tx_consumed = app.direct_tx_consumed,
        .direct_tx_bytes = app.direct_tx_bytes,
        .direct_tx_dropped = app.direct_tx_dropped,
        .direct_tx_retries = app.direct_tx_retries,
        .direct_tx_budget_yields = app.direct_tx_budget_yields,
        .direct_tx_pending_full = app.direct_tx_pending_full,
        .direct_tx_pending_max = app.direct_tx_pending_max,
        .direct_tx_lane_age_ns_sum = app.direct_tx_lane_age_ns_sum,
        .direct_tx_lane_age_ns_max = app.direct_tx_lane_age_ns_max,
        .direct_tx_send_ns_sum = app.direct_tx_send_ns_sum,
        .direct_tx_send_ns_max = app.direct_tx_send_ns_max,
        .rx_buf_cache_local_hits = app.rx_buf_cache_local_hits,
        .rx_buf_cache_refill_starvation = app.rx_buf_cache_refill_starvation,
        .rx_buf_cache_remote_return_batches = app.rx_buf_cache_remote_return_batches,
        .rx_buf_cache_remote_return_buffers = app.rx_buf_cache_remote_return_buffers,
        .rx_buf_cache_occupancy_max = app.rx_buf_cache_occupancy_max,
        .worker_tx_ns = app.worker_tx_ns,
    };
}

fn countersNonDecreasing(a: Counters, b: Counters) bool {
    return b.direct_tx_consumed >= a.direct_tx_consumed and
        b.direct_tx_bytes >= a.direct_tx_bytes and
        b.direct_tx_dropped >= a.direct_tx_dropped and
        b.direct_tx_retries >= a.direct_tx_retries and
        b.direct_tx_budget_yields >= a.direct_tx_budget_yields and
        b.direct_tx_pending_full >= a.direct_tx_pending_full and
        b.direct_tx_pending_max >= a.direct_tx_pending_max and
        b.direct_tx_lane_age_ns_sum >= a.direct_tx_lane_age_ns_sum and
        b.direct_tx_lane_age_ns_max >= a.direct_tx_lane_age_ns_max and
        b.direct_tx_send_ns_sum >= a.direct_tx_send_ns_sum and
        b.direct_tx_send_ns_max >= a.direct_tx_send_ns_max and
        b.rx_buf_cache_local_hits >= a.rx_buf_cache_local_hits and
        b.rx_buf_cache_refill_starvation >= a.rx_buf_cache_refill_starvation and
        b.rx_buf_cache_remote_return_batches >= a.rx_buf_cache_remote_return_batches and
        b.rx_buf_cache_remote_return_buffers >= a.rx_buf_cache_remote_return_buffers and
        b.rx_buf_cache_occupancy_max >= a.rx_buf_cache_occupancy_max and
        b.worker_tx_ns >= a.worker_tx_ns;
}

fn lerpCounter(a: u64, b: u64, off: u64, dt: u64) ?u64 {
    if (b < a or dt == 0 or off > dt) return null;
    const num: u128 = @as(u128, a) * (dt - off) + @as(u128, b) * off;
    return @intCast(num / dt);
}

fn lerpCounters(a: Counters, b: Counters, off: u64, dt: u64) ?Counters {
    return .{
        .direct_tx_consumed = lerpCounter(a.direct_tx_consumed, b.direct_tx_consumed, off, dt) orelse return null,
        .direct_tx_bytes = lerpCounter(a.direct_tx_bytes, b.direct_tx_bytes, off, dt) orelse return null,
        .direct_tx_dropped = lerpCounter(a.direct_tx_dropped, b.direct_tx_dropped, off, dt) orelse return null,
        .direct_tx_retries = lerpCounter(a.direct_tx_retries, b.direct_tx_retries, off, dt) orelse return null,
        .direct_tx_budget_yields = lerpCounter(a.direct_tx_budget_yields, b.direct_tx_budget_yields, off, dt) orelse return null,
        .direct_tx_pending_full = lerpCounter(a.direct_tx_pending_full, b.direct_tx_pending_full, off, dt) orelse return null,
        .direct_tx_pending_max = lerpCounter(a.direct_tx_pending_max, b.direct_tx_pending_max, off, dt) orelse return null,
        .direct_tx_lane_age_ns_sum = lerpCounter(a.direct_tx_lane_age_ns_sum, b.direct_tx_lane_age_ns_sum, off, dt) orelse return null,
        .direct_tx_lane_age_ns_max = lerpCounter(a.direct_tx_lane_age_ns_max, b.direct_tx_lane_age_ns_max, off, dt) orelse return null,
        .direct_tx_send_ns_sum = lerpCounter(a.direct_tx_send_ns_sum, b.direct_tx_send_ns_sum, off, dt) orelse return null,
        .direct_tx_send_ns_max = lerpCounter(a.direct_tx_send_ns_max, b.direct_tx_send_ns_max, off, dt) orelse return null,
        .rx_buf_cache_local_hits = lerpCounter(a.rx_buf_cache_local_hits, b.rx_buf_cache_local_hits, off, dt) orelse return null,
        .rx_buf_cache_refill_starvation = lerpCounter(a.rx_buf_cache_refill_starvation, b.rx_buf_cache_refill_starvation, off, dt) orelse return null,
        .rx_buf_cache_remote_return_batches = lerpCounter(a.rx_buf_cache_remote_return_batches, b.rx_buf_cache_remote_return_batches, off, dt) orelse return null,
        .rx_buf_cache_remote_return_buffers = lerpCounter(a.rx_buf_cache_remote_return_buffers, b.rx_buf_cache_remote_return_buffers, off, dt) orelse return null,
        .rx_buf_cache_occupancy_max = lerpCounter(a.rx_buf_cache_occupancy_max, b.rx_buf_cache_occupancy_max, off, dt) orelse return null,
        .worker_tx_ns = lerpCounter(a.worker_tx_ns, b.worker_tx_ns, off, dt) orelse return null,
    };
}

const Bracket = struct {
    lower: usize,
    exact: bool,
};

fn findBracket(points: []const ServerPoint, t: u64) ?Bracket {
    if (points.len == 0) return null;
    var lo: usize = 0;
    var hi: usize = points.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (points[mid].time_ns < t) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    if (lo < points.len and points[lo].time_ns == t) return .{ .lower = lo, .exact = true };
    if (lo == 0 or lo >= points.len) return null;
    return .{ .lower = lo - 1, .exact = false };
}

fn valueAt(points: []const ServerPoint, t: u64, bracket: Bracket, key: AppKey) ?Counters {
    if (bracket.exact) {
        const app = findApp(&points[bracket.lower].sample, key) orelse return null;
        return countersOf(app);
    }
    const lower = bracket.lower;
    if (lower + 1 >= points.len) return null;
    const a_app = findApp(&points[lower].sample, key) orelse return null;
    const b_app = findApp(&points[lower + 1].sample, key) orelse return null;
    const dt = points[lower + 1].time_ns - points[lower].time_ns;
    if (dt == 0 or t < points[lower].time_ns or t > points[lower + 1].time_ns) return null;
    const off = t - points[lower].time_ns;
    return lerpCounters(countersOf(a_app), countersOf(b_app), off, dt);
}

fn monotonicAcross(points: []const ServerPoint, start_idx: usize, end_idx: usize, key: AppKey) bool {
    if (start_idx > end_idx) return false;
    var i = start_idx;
    while (i < end_idx) : (i += 1) {
        const a_app = findApp(&points[i].sample, key) orelse return false;
        const b_app = findApp(&points[i + 1].sample, key) orelse return false;
        if (!countersNonDecreasing(countersOf(a_app), countersOf(b_app))) return false;
    }
    return findApp(&points[end_idx].sample, key) != null;
}

fn readAllFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{path}, 0);
    defer allocator.free(path_z);
    const fd = c.open(path_z.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return error.FileOpenFailed;
    defer _ = c.close(fd);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..@intCast(n)]);
    }
    return out.toOwnedSlice(allocator);
}

fn deleteFile(path: []const u8) void {
    var path_z: [256]u8 = undefined;
    if (path.len >= path_z.len) return;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    _ = c.unlink(@ptrCast(&path_z));
}

fn writeAllFile(allocator: std.mem.Allocator, path: []const u8, content: []const u8) !void {
    const path_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{path}, 0);
    defer allocator.free(path_z);
    const fd = c.open(path_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o644));
    if (fd < 0) return error.FileOpenFailed;
    defer _ = c.close(fd);
    var off: usize = 0;
    while (off < content.len) {
        const n = c.write(fd, content[off..].ptr, content.len - off);
        if (n <= 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

fn parseClientWindows(allocator: std.mem.Allocator, text: []const u8, skipped: *usize) ![]ClientWindow {
    var windows: std.ArrayListUnmanaged(ClientWindow) = .empty;
    errdefer windows.deinit(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (line[0] != '{') {
            skipped.* += 1;
            continue;
        }
        const parsed = std.json.parseFromSlice(ClientJsonRow, allocator, line, .{ .ignore_unknown_fields = true }) catch {
            skipped.* += 1;
            continue;
        };
        defer parsed.deinit();
        const row = parsed.value;
        if (row.window_end_ns <= row.window_start_ns) {
            skipped.* += 1;
            continue;
        }
        try windows.append(allocator, .{
            .window_start_ns = row.window_start_ns,
            .window_end_ns = row.window_end_ns,
            .t_s = row.t_s,
            .qps = row.qps,
            .p99_ms = row.p99_ms,
            .success_qps = row.success_qps,
            .error_qps = row.error_qps,
        });
    }
    return windows.toOwnedSlice(allocator);
}

fn freePoints(allocator: std.mem.Allocator, points: []ServerPoint) void {
    for (points) |*point| point.sample.deinit(allocator);
    allocator.free(points);
}

fn pointLessThan(_: void, a: ServerPoint, b: ServerPoint) bool {
    return a.time_ns < b.time_ns;
}

fn parseServerPoints(allocator: std.mem.Allocator, text: []const u8, skipped: *usize) ![]ServerPoint {
    var points: std.ArrayListUnmanaged(ServerPoint) = .empty;
    errdefer {
        for (points.items) |*point| point.sample.deinit(allocator);
        points.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        var sample = server_sample.parse(allocator, line) catch return error.BadServerSample;
        errdefer sample.deinit(allocator);
        if (sample.sample_time_ns == 0) {
            sample.deinit(allocator);
            skipped.* += 1;
            continue;
        }
        try points.append(allocator, .{ .time_ns = sample.sample_time_ns, .sample = sample });
    }
    std.mem.sort(ServerPoint, points.items, {}, pointLessThan);
    // 合并同时间戳（保留最后一条），避免插值 dt=0。
    var write_idx: usize = 0;
    for (points.items) |point| {
        if (write_idx > 0 and points.items[write_idx - 1].time_ns == point.time_ns) {
            points.items[write_idx - 1].sample.deinit(allocator);
            points.items[write_idx - 1] = point;
        } else {
            points.items[write_idx] = point;
            write_idx += 1;
        }
    }
    points.items.len = write_idx;
    return points.toOwnedSlice(allocator);
}

fn appendFmt(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    var buf: [512]u8 = undefined;
    const piece = std.fmt.bufPrint(&buf, fmt, args) catch {
        const big = try std.fmt.allocPrint(allocator, fmt, args);
        defer allocator.free(big);
        try out.appendSlice(allocator, big);
        return;
    };
    try out.appendSlice(allocator, piece);
}

fn appendAppDelta(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, key: AppKey, delta: Counters) !void {
    try appendFmt(out, allocator,
        "{{\"app_id\":{d},\"runtime_slot\":{d},\"generation\":{d}," ++
            "\"direct_tx_consumed_delta\":{d},\"direct_tx_bytes_delta\":{d}," ++
            "\"direct_tx_dropped_delta\":{d},\"direct_tx_retries_delta\":{d}," ++
            "\"direct_tx_budget_yields_delta\":{d},\"direct_tx_pending_full_delta\":{d}," ++
            "\"direct_tx_pending_max_delta\":{d}," ++
            "\"direct_tx_lane_age_ns_sum_delta\":{d},\"direct_tx_send_ns_sum_delta\":{d}," ++
            "\"direct_tx_lane_age_ns_max_delta\":{d},\"direct_tx_send_ns_max_delta\":{d}," ++
            "\"rx_buf_cache_local_hits_delta\":{d},\"rx_buf_cache_refill_starvation_delta\":{d}," ++
            "\"rx_buf_cache_remote_return_batches_delta\":{d}," ++
            "\"rx_buf_cache_remote_return_buffers_delta\":{d}," ++
            "\"rx_buf_cache_occupancy_max_delta\":{d},\"worker_tx_ns_delta\":{d}}}",
        .{
            key.app_id,
            key.runtime_slot,
            key.generation,
            delta.direct_tx_consumed,
            delta.direct_tx_bytes,
            delta.direct_tx_dropped,
            delta.direct_tx_retries,
            delta.direct_tx_budget_yields,
            delta.direct_tx_pending_full,
            delta.direct_tx_pending_max,
            delta.direct_tx_lane_age_ns_sum,
            delta.direct_tx_send_ns_sum,
            delta.direct_tx_lane_age_ns_max,
            delta.direct_tx_send_ns_max,
            delta.rx_buf_cache_local_hits,
            delta.rx_buf_cache_refill_starvation,
            delta.rx_buf_cache_remote_return_batches,
            delta.rx_buf_cache_remote_return_buffers,
            delta.rx_buf_cache_occupancy_max,
            delta.worker_tx_ns,
        },
    );
}

fn subSat(a: u64, b: u64) u64 {
    return if (b >= a) b - a else 0;
}

fn countersDelta(start: Counters, end: Counters) Counters {
    return .{
        .direct_tx_consumed = subSat(start.direct_tx_consumed, end.direct_tx_consumed),
        .direct_tx_bytes = subSat(start.direct_tx_bytes, end.direct_tx_bytes),
        .direct_tx_dropped = subSat(start.direct_tx_dropped, end.direct_tx_dropped),
        .direct_tx_retries = subSat(start.direct_tx_retries, end.direct_tx_retries),
        .direct_tx_budget_yields = subSat(start.direct_tx_budget_yields, end.direct_tx_budget_yields),
        .direct_tx_pending_full = subSat(start.direct_tx_pending_full, end.direct_tx_pending_full),
        .direct_tx_pending_max = subSat(start.direct_tx_pending_max, end.direct_tx_pending_max),
        .direct_tx_lane_age_ns_sum = subSat(start.direct_tx_lane_age_ns_sum, end.direct_tx_lane_age_ns_sum),
        .direct_tx_lane_age_ns_max = subSat(start.direct_tx_lane_age_ns_max, end.direct_tx_lane_age_ns_max),
        .direct_tx_send_ns_sum = subSat(start.direct_tx_send_ns_sum, end.direct_tx_send_ns_sum),
        .direct_tx_send_ns_max = subSat(start.direct_tx_send_ns_max, end.direct_tx_send_ns_max),
        .rx_buf_cache_local_hits = subSat(start.rx_buf_cache_local_hits, end.rx_buf_cache_local_hits),
        .rx_buf_cache_refill_starvation = subSat(start.rx_buf_cache_refill_starvation, end.rx_buf_cache_refill_starvation),
        .rx_buf_cache_remote_return_batches = subSat(start.rx_buf_cache_remote_return_batches, end.rx_buf_cache_remote_return_batches),
        .rx_buf_cache_remote_return_buffers = subSat(start.rx_buf_cache_remote_return_buffers, end.rx_buf_cache_remote_return_buffers),
        .rx_buf_cache_occupancy_max = subSat(start.rx_buf_cache_occupancy_max, end.rx_buf_cache_occupancy_max),
        .worker_tx_ns = subSat(start.worker_tx_ns, end.worker_tx_ns),
    };
}

/// 对单个客户端窗口执行服务端累计计数器插值配对，返回本窗口 JSON 行。
fn pairWindow(
    allocator: std.mem.Allocator,
    points: []const ServerPoint,
    window: ClientWindow,
    result: *ExportResult,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    const ws = window.window_start_ns;
    const we = window.window_end_ns;
    const start_bracket = findBracket(points, ws);
    const end_bracket = findBracket(points, we);
    if (start_bracket == null or end_bracket == null) {
        result.unpaired_windows += 1;
        try appendFmt(&out, allocator,
            "{{\"window_start_ns\":{d},\"window_end_ns\":{d},\"t_s\":{d:.2}," ++
                "\"client_qps\":{d:.1},\"client_success_qps\":{d:.1},\"client_error_qps\":{d:.1}," ++
                "\"client_p99_ms\":{d:.3},\"valid\":false,\"reason\":\"insufficient_coverage\"," ++
                "\"bracket_start_ns\":0,\"bracket_end_ns\":0,\"dropped_apps\":0,\"apps\":[]}}\n",
            .{ ws, we, window.t_s, window.qps, window.success_qps, window.error_qps, window.p99_ms },
        );
        return out.toOwnedSlice(allocator);
    }
    const sb = start_bracket.?;
    const eb = end_bracket.?;
    const start_sample_idx = sb.lower;
    const end_sample_idx = if (eb.exact) eb.lower else eb.lower + 1;
    const bracket_start_ns = points[start_sample_idx].time_ns;
    const bracket_end_ns = points[end_sample_idx].time_ns;

    var emitted: usize = 0;
    var dropped: usize = 0;
    var apps_json: std.ArrayListUnmanaged(u8) = .empty;
    defer apps_json.deinit(allocator);
    for (points[start_sample_idx].sample.apps) |*app_ref| {
        const key = keyOf(app_ref);
        if (!monotonicAcross(points, start_sample_idx, end_sample_idx, key)) {
            dropped += 1;
            continue;
        }
        const start_val = valueAt(points, ws, sb, key) orelse {
            dropped += 1;
            continue;
        };
        const end_val = valueAt(points, we, eb, key) orelse {
            dropped += 1;
            continue;
        };
        if (emitted > 0) try apps_json.append(allocator, ',');
        try appendAppDelta(&apps_json, allocator, key, countersDelta(start_val, end_val));
        emitted += 1;
    }
    result.paired_windows += 1;
    result.apps_emitted += emitted;
    result.dropped_apps += dropped;
    try appendFmt(&out, allocator,
        "{{\"window_start_ns\":{d},\"window_end_ns\":{d},\"t_s\":{d:.2}," ++
            "\"client_qps\":{d:.1},\"client_success_qps\":{d:.1},\"client_error_qps\":{d:.1}," ++
            "\"client_p99_ms\":{d:.3},\"valid\":true,\"reason\":\"ok\"," ++
            "\"bracket_start_ns\":{d},\"bracket_end_ns\":{d},\"dropped_apps\":{d},\"apps\":[",
        .{ ws, we, window.t_s, window.qps, window.success_qps, window.error_qps, window.p99_ms, bracket_start_ns, bracket_end_ns, dropped },
    );
    try out.appendSlice(allocator, apps_json.items);
    try out.appendSlice(allocator, "]}\n");
    return out.toOwnedSlice(allocator);
}

pub fn exportPairing(
    allocator: std.mem.Allocator,
    client_jsonl_path: []const u8,
    server_jsonl_path: []const u8,
    output_path: []const u8,
) !ExportResult {
    const client_text = try readAllFile(allocator, client_jsonl_path);
    defer allocator.free(client_text);
    const server_text = try readAllFile(allocator, server_jsonl_path);
    defer allocator.free(server_text);

    var result = ExportResult{};
    const windows = try parseClientWindows(allocator, client_text, &result.skipped_client_rows);
    defer allocator.free(windows);
    const points = try parseServerPoints(allocator, server_text, &result.skipped_server_rows);
    defer freePoints(allocator, points);
    if (windows.len == 0) return error.NoClientWindows;
    if (points.len == 0) return error.NoServerSamples;

    var output: std.ArrayListUnmanaged(u8) = .empty;
    defer output.deinit(allocator);
    result.windows = windows.len;
    for (windows) |window| {
        const line = try pairWindow(allocator, points, window, &result);
        defer allocator.free(line);
        try output.appendSlice(allocator, line);
    }
    try writeAllFile(allocator, output_path, output.items);
    return result;
}

test "server_pairing: interpolates cumulative counters at exact client window boundaries" {
    const fixture_client =
        \\{"window_start_ns":1000,"window_end_ns":3000,"t_s":1.0,"qps":100.0,"success_qps":99.0,"error_qps":1.0,"p99_ms":2.5}
        \\{"window_start_ns":3000,"window_end_ns":5000,"t_s":2.0,"qps":120.0,"success_qps":120.0,"error_qps":0.0,"p99_ms":3.0}
    ;
    const fixture_server =
        \\{"sample_time_ns":500,"app_runtimes":[{"app_id":7,"runtime_slot":1,"generation":3,"running":true,"direct_tx_consumed":0,"direct_tx_bytes":0}]}
        \\{"sample_time_ns":2500,"app_runtimes":[{"app_id":7,"runtime_slot":1,"generation":3,"running":true,"direct_tx_consumed":200,"direct_tx_bytes":2000}]}
        \\{"sample_time_ns":4500,"app_runtimes":[{"app_id":7,"runtime_slot":1,"generation":3,"running":true,"direct_tx_consumed":400,"direct_tx_bytes":4000}]}
        \\{"sample_time_ns":6500,"app_runtimes":[{"app_id":7,"runtime_slot":1,"generation":3,"running":true,"direct_tx_consumed":600,"direct_tx_bytes":6000}]}
    ;
    const allocator = std.testing.allocator;
    var skipped: usize = 0;
    const windows = try parseClientWindows(allocator, fixture_client, &skipped);
    defer allocator.free(windows);
    try std.testing.expectEqual(@as(usize, 2), windows.len);
    const points = try parseServerPoints(allocator, fixture_server, &skipped);
    defer freePoints(allocator, points);
    var result = ExportResult{};
    const line1 = try pairWindow(allocator, points, windows[0], &result);
    defer allocator.free(line1);
    try std.testing.expect(std.mem.indexOf(u8, line1, "\"valid\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, line1, "\"direct_tx_consumed_delta\":200") != null);
    try std.testing.expect(std.mem.indexOf(u8, line1, "\"direct_tx_bytes_delta\":2000") != null);
    try std.testing.expect(std.mem.indexOf(u8, line1, "\"bracket_start_ns\":500") != null);
    try std.testing.expect(std.mem.indexOf(u8, line1, "\"bracket_end_ns\":4500") != null);
    const line2 = try pairWindow(allocator, points, windows[1], &result);
    defer allocator.free(line2);
    try std.testing.expect(std.mem.indexOf(u8, line2, "\"direct_tx_consumed_delta\":200") != null);
    try std.testing.expectEqual(@as(usize, 2), result.paired_windows);
    try std.testing.expectEqual(@as(usize, 2), result.apps_emitted);
    try std.testing.expectEqual(@as(usize, 0), result.unpaired_windows);
}

test "server_pairing: marks uncovered windows unpaired and drops reset/missing apps" {
    const fixture_client =
        \\{"window_start_ns":0,"window_end_ns":1000,"t_s":1.0,"qps":10.0}
        \\{"window_start_ns":1000,"window_end_ns":2000,"t_s":2.0,"qps":10.0}
    ;
    // 0..1000 缺少 <=0 的采样点 → unpaired；1000..2000 的 app 7 计数回退 → dropped。
    const fixture_server =
        \\{"sample_time_ns":500,"app_runtimes":[{"app_id":7,"runtime_slot":1,"generation":1,"running":true,"direct_tx_consumed":10}]}
        \\{"sample_time_ns":1000,"app_runtimes":[{"app_id":7,"runtime_slot":1,"generation":1,"running":true,"direct_tx_consumed":20}]}
        \\{"sample_time_ns":1500,"app_runtimes":[{"app_id":7,"runtime_slot":1,"generation":1,"running":true,"direct_tx_consumed":5}]}
        \\{"sample_time_ns":3000,"app_runtimes":[{"app_id":7,"runtime_slot":1,"generation":1,"running":true,"direct_tx_consumed":30}]}
    ;
    const allocator = std.testing.allocator;
    var skipped: usize = 0;
    const windows = try parseClientWindows(allocator, fixture_client, &skipped);
    defer allocator.free(windows);
    const points = try parseServerPoints(allocator, fixture_server, &skipped);
    defer freePoints(allocator, points);
    var result = ExportResult{};
    const line1 = try pairWindow(allocator, points, windows[0], &result);
    defer allocator.free(line1);
    try std.testing.expect(std.mem.indexOf(u8, line1, "\"valid\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, line1, "insufficient_coverage") != null);
    const line2 = try pairWindow(allocator, points, windows[1], &result);
    defer allocator.free(line2);
    try std.testing.expect(std.mem.indexOf(u8, line2, "\"valid\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, line2, "\"dropped_apps\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, line2, "\"apps\":[]") != null);
    try std.testing.expectEqual(@as(usize, 1), result.unpaired_windows);
    try std.testing.expectEqual(@as(usize, 1), result.paired_windows);
    try std.testing.expectEqual(@as(usize, 1), result.dropped_apps);
}

test "server_pairing: exportPairing writes paired jsonl for files" {
    const allocator = std.testing.allocator;
    const ts = @import("../stats/time.zig").nanoTimestamp();
    var client_buf: [96]u8 = undefined;
    var server_buf: [96]u8 = undefined;
    var out_buf: [96]u8 = undefined;
    const client_path = try std.fmt.bufPrint(&client_buf, "/tmp/zlbench-pair-c-{d}.jsonl", .{ts});
    const server_path = try std.fmt.bufPrint(&server_buf, "/tmp/zlbench-pair-s-{d}.jsonl", .{ts});
    const out_path = try std.fmt.bufPrint(&out_buf, "/tmp/zlbench-pair-o-{d}.jsonl", .{ts});
    defer deleteFile(client_path);
    defer deleteFile(server_path);
    defer deleteFile(out_path);

    const client =
        "{\"window_start_ns\":1000,\"window_end_ns\":2000,\"t_s\":1.0,\"qps\":50.0,\"success_qps\":50.0,\"error_qps\":0.0,\"p99_ms\":1.0}\n";
    const server =
        "{\"sample_time_ns\":500,\"app_runtimes\":[{\"app_id\":1,\"runtime_slot\":0,\"generation\":1,\"running\":true,\"direct_tx_consumed\":0,\"direct_tx_bytes\":0}]}\n" ++
        "{\"sample_time_ns\":3500,\"app_runtimes\":[{\"app_id\":1,\"runtime_slot\":0,\"generation\":1,\"running\":true,\"direct_tx_consumed\":300,\"direct_tx_bytes\":3000}]}\n";
    try writeAllFile(allocator, client_path, client);
    try writeAllFile(allocator, server_path, server);
    const res = try exportPairing(allocator, client_path, server_path, out_path);
    try std.testing.expectEqual(@as(usize, 1), res.windows);
    try std.testing.expectEqual(@as(usize, 1), res.paired_windows);
    try std.testing.expectEqual(@as(usize, 1), res.apps_emitted);
    const text = try readAllFile(allocator, out_path);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"direct_tx_consumed_delta\":100") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"direct_tx_bytes_delta\":1000") != null);
}
