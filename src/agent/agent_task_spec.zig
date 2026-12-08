//! Agent dispatch 请求体解析：将 HTTP body 转为 TaskSpec。
//!
//! 从 agent.zig 拆出（按 RPC 请求解析职责重构）。fail-closed：非法 JSON
//! 或缺少 target_url 一律返回 null，由调用方回 400。

const std = @import("std");

pub const TaskSpec = struct {
    target_url: []const u8 = "",
    concurrency: usize = 1000,
    threads: usize = 0,
    duration_s: f64 = 10.0,
    streams: usize = 1,
    proto: []const u8 = "",
    t0_ns: u64 = 0,
    live_samples: bool = false,
    /// 其余 CLI 参数统一透传（--method/--data/--rate/--pipeline/--header/...），
    /// 避免 Agent 侧字段白名单化导致分布式参数静默丢失。
    extra_args: []const []const u8 = &.{},
};

/// 解析 dispatch body（std.json，fail-closed：非法 JSON 或缺 target_url 返回 null）
pub fn parseTaskSpec(allocator: std.mem.Allocator, req: []const u8) ?TaskSpec {
    const body_idx = std.mem.indexOf(u8, req, "\r\n\r\n") orelse return null;
    const body = req[body_idx + 4 ..];
    const start = std.mem.indexOfScalar(u8, body, '{') orelse return null;
    const end = std.mem.lastIndexOfScalar(u8, body, '}') orelse return null;
    if (end <= start) return null;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body[start .. end + 1], .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;

    var spec = TaskSpec{};
    const url_keys = [_][]const u8{ "target_url", "url" };
    for (url_keys) |k| {
        if (obj.get(k)) |v| if (v == .string and v.string.len > 0) {
            spec.target_url = allocator.dupe(u8, v.string) catch return null;
        };
    }
    if (spec.target_url.len == 0) return null;

    if (obj.get("proto")) |v| {
        if (v == .string and v.string.len > 0) spec.proto = v.string;
    }
    spec.concurrency = numField(obj, "concurrency", spec.concurrency);
    spec.threads = numField(obj, "threads", spec.threads);
    spec.streams = numField(obj, "streams", spec.streams);
    spec.duration_s = numFloatField(obj, "duration_s", spec.duration_s);
    spec.t0_ns = numField(obj, "t0_ns", @as(usize, 0));
    if (obj.get("live_samples")) |v| spec.live_samples = v == .bool and v.bool;

    if (obj.get("extra_args")) |v| {
        if (v == .array and v.array.items.len > 0) {
            const items = allocator.alloc([]const u8, v.array.items.len) catch return null;
            var n: usize = 0;
            for (v.array.items) |item| {
                if (item != .string) continue;
                items[n] = allocator.dupe(u8, item.string) catch return null;
                n += 1;
            }
            spec.extra_args = items[0..n];
        }
    }
    return spec;
}

pub fn numField(obj: std.json.ObjectMap, key: []const u8, dflt: usize) usize {
    const v = obj.get(key) orelse return dflt;
    return switch (v) {
        .integer => |n| if (n > 0) @intCast(n) else dflt,
        .float => |f| if (f > 0) @intFromFloat(f) else dflt,
        else => dflt,
    };
}

pub fn numFloatField(obj: std.json.ObjectMap, key: []const u8, dflt: f64) f64 {
    const v = obj.get(key) orelse return dflt;
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => dflt,
    };
}
