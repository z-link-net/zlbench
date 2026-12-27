//! P7 D7.1: 运行产物索引（artifact index）JSON manifest。
//!
//! 将同一次运行生成的 HTML/Prom/Markdown/CSV/JUnit/timeseries 等产物路径、
//! 运行环境标识及结果摘要写入一个可被 CI/报表工具消费的 JSON 索引。

const std = @import("std");
const swallowed = @import("../swallowed.zig");

const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
});

pub const Artifact = struct {
    kind: []const u8,
    path: []const u8,
};

/// 收集产物路径的小容器（最多 8 项，跳过空路径）。
pub const Collector = struct {
    pub const CAPACITY: usize = 8;
    items: [CAPACITY]Artifact = undefined,
    count: usize = 0,

    pub fn add(self: *Collector, kind: []const u8, path: ?[]const u8) void {
        const p = path orelse return;
        if (p.len == 0 or self.count >= CAPACITY) return;
        self.items[self.count] = .{ .kind = kind, .path = p };
        self.count += 1;
    }

    pub fn slice(self: *const Collector) []const Artifact {
        return self.items[0..self.count];
    }
};

pub const Meta = struct {
    run_id: []const u8 = "",
    timestamp: []const u8 = "",
    version: []const u8 = "",
    git_sha: []const u8 = "",
    sut_sha: []const u8 = "",
    nodes: []const u8 = "",
    target_url: []const u8 = "",
    proto: []const u8 = "",
    duration_s: f64 = 0,
    concurrency: usize = 0,
    workers: usize = 0,
    valid: bool = false,
    validity_reason: []const u8 = "",
    qps: f64 = 0,
    p99_ms: f64 = 0,
    requests_completed: u64 = 0,
    requests_failed: u64 = 0,
    status_2xx: u64 = 0,
    errors_total: u64 = 0,
    timeseries_rows: usize = 0,
    artifacts: []const Artifact = &.{},
};

fn appendEscaped(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => {
                if (ch < 0x20) {
                    var esc: [6]u8 = undefined;
                    const piece = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{ch}) catch return error.FormatFailed;
                    try out.appendSlice(allocator, piece);
                } else {
                    try out.append(allocator, ch);
                }
            },
        }
    }
    try out.append(allocator, '"');
}

fn appendFmt(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    var buf: [256]u8 = undefined;
    const piece = std.fmt.bufPrint(&buf, fmt, args) catch blk: {
        const big = try std.fmt.allocPrint(allocator, fmt, args);
        defer allocator.free(big);
        try out.appendSlice(allocator, big);
        break :blk null;
    };
    if (piece) |p| try out.appendSlice(allocator, p);
}

/// 构造 artifact index JSON（调用方负责 free）。
pub fn buildJson(allocator: std.mem.Allocator, meta: Meta) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\n  \"version\":1,\n  \"run\":{");
    try out.appendSlice(allocator, "\"run_id\":");
    try appendEscaped(&out, allocator, meta.run_id);
    try out.appendSlice(allocator, ",\"timestamp\":");
    try appendEscaped(&out, allocator, meta.timestamp);
    try out.appendSlice(allocator, ",\"version\":");
    try appendEscaped(&out, allocator, meta.version);
    try out.appendSlice(allocator, ",\"git_sha\":");
    try appendEscaped(&out, allocator, meta.git_sha);
    try out.appendSlice(allocator, ",\"sut_sha\":");
    try appendEscaped(&out, allocator, meta.sut_sha);
    try out.appendSlice(allocator, ",\"nodes\":");
    try appendEscaped(&out, allocator, meta.nodes);
    try out.appendSlice(allocator, "},\n  \"target\":{\"url\":");
    try appendEscaped(&out, allocator, meta.target_url);
    try out.appendSlice(allocator, ",\"proto\":");
    try appendEscaped(&out, allocator, meta.proto);
    try appendFmt(&out, allocator, ",\"duration_s\":{d:.3},\"concurrency\":{d},\"workers\":{d}}},\n", .{
        meta.duration_s, meta.concurrency, meta.workers,
    });
    try appendFmt(&out, allocator, "  \"result\":{{\"valid\":{},\"validity_reason\":", .{meta.valid});
    try appendEscaped(&out, allocator, meta.validity_reason);
    try appendFmt(&out, allocator, ",\"qps\":{d:.2},\"p99_ms\":{d:.3},\"requests_completed\":{d},\"requests_failed\":{d},\"status_2xx\":{d},\"errors_total\":{d},\"timeseries_rows\":{d}}},\n", .{
        meta.qps,
        meta.p99_ms,
        meta.requests_completed,
        meta.requests_failed,
        meta.status_2xx,
        meta.errors_total,
        meta.timeseries_rows,
    });
    try out.appendSlice(allocator, "  \"artifacts\":[");
    for (meta.artifacts, 0..) |artifact, idx| {
        if (idx != 0) try out.appendSlice(allocator, ",");
        try out.appendSlice(allocator, "{\"kind\":");
        try appendEscaped(&out, allocator, artifact.kind);
        try out.appendSlice(allocator, ",\"path\":");
        try appendEscaped(&out, allocator, artifact.path);
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "]\n}\n");
    return out.toOwnedSlice(allocator);
}

pub fn writeToFile(allocator: std.mem.Allocator, path: []const u8, meta: Meta) !void {
    const content = try buildJson(allocator, meta);
    defer allocator.free(content);
    const p_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{path}, 0);
    defer allocator.free(p_z);
    const fd = c.open(p_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o644));
    if (fd < 0) return error.FileOpenFailed;
    defer _ = c.close(fd);
    var written: usize = 0;
    while (written < content.len) {
        const n = c.write(fd, content[written..].ptr, content.len - written);
        if (n <= 0) return error.WriteFailed;
        written += @intCast(n);
    }
}

test "artifact_index: emits parseable json with escaped strings and artifact list" {
    const allocator = std.testing.allocator;
    const artifacts = [_]Artifact{
        .{ .kind = "html", .path = "/tmp/run\\result \"x\".html" },
        .{ .kind = "timeseries", .path = "/tmp/run.csv" },
    };
    const json = try buildJson(allocator, .{
        .run_id = "abc123",
        .timestamp = "2026-12-27T00:00:00Z",
        .version = "1.2.3",
        .git_sha = "deadbeef",
        .sut_sha = "cafebabe",
        .nodes = "local",
        .target_url = "http://127.0.0.1:8080/",
        .proto = "HTTP/1.1",
        .duration_s = 30.0,
        .concurrency = 100,
        .workers = 8,
        .valid = true,
        .validity_reason = "ok",
        .qps = 12345.6,
        .p99_ms = 2.5,
        .requests_completed = 370000,
        .requests_failed = 2,
        .status_2xx = 369998,
        .errors_total = 2,
        .timeseries_rows = 30,
        .artifacts = &artifacts,
    });
    defer allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("version").?.integer);
    const run = parsed.value.object.get("run").?.object;
    try std.testing.expectEqualStrings("abc123", run.get("run_id").?.string);
    const result = parsed.value.object.get("result").?.object;
    try std.testing.expect(result.get("valid").?.bool);
    try std.testing.expectEqual(@as(i64, 2), result.get("errors_total").?.integer);
    const list = parsed.value.object.get("artifacts").?.array;
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqualStrings("/tmp/run\\result \"x\".html", list.items[0].object.get("path").?.string);
}

test "artifact_index: collector skips empty paths and caps capacity" {
    var collector = Collector{};
    collector.add("html", null);
    collector.add("prometheus", "");
    collector.add("csv", "/tmp/a.csv");
    collector.add("junit", "/tmp/a.xml");
    try std.testing.expectEqual(@as(usize, 2), collector.count);
    try std.testing.expectEqualStrings("csv", collector.slice()[0].kind);
    var i: usize = 0;
    while (i < 20) : (i += 1) collector.add("x", "/tmp/x");
    try std.testing.expectEqual(Collector.CAPACITY, collector.count);
}

test "artifact_index: writeToFile creates manifest on disk" {
    const allocator = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/zlbench-artifact-index-{d}.json", .{@import("../stats/time.zig").nanoTimestamp()});
    defer std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), path) catch {
        swallowed.note(.temp_cleanup);
    };
    try writeToFile(allocator, path, .{ .run_id = "disk-test", .valid = true });
    const text = try std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), path, allocator, .limited(4096));
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"run_id\":\"disk-test\"") != null);
}
