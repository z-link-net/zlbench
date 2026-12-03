// swallowed.zig — zlbench 压测引擎/工具路径的吞错计数点。
//
// 规范：禁止裸 `catch {}`。连接驱动、协议回调、清理等失败没有返回通道时，
// 至少累加原子计数，避免压测结果被静默偏差污染。

const std = @import("std");

pub const Site = enum(u8) {
    agent_rpc,
    grpc_connect,
    http_connect,
    http_drive,
    qpack_feed,
    ws_connect,
    worker_drive,
    sched_setaffinity,
    temp_cleanup,
    template_render,
    webui_send,
    thread_yield,
};

const SLOT_COUNT = 16;

var counters = [_]std.atomic.Value(u64){std.atomic.Value(u64).init(0)} ** SLOT_COUNT;

comptime {
    if (@typeInfo(Site).@"enum".fields.len > SLOT_COUNT) @compileError("Site 分类超过 SLOT_COUNT");
}

pub inline fn note(site: Site) void {
    _ = counters[@intFromEnum(site)].fetchAdd(1, .monotonic);
}

pub inline fn count(site: Site) u64 {
    return counters[@intFromEnum(site)].load(.monotonic);
}

pub fn totalCount() u64 {
    var total: u64 = 0;
    inline for (@typeInfo(Site).@"enum".fields) |f| {
        total += counters[f.value].load(.monotonic);
    }
    return total;
}

/// Format non-zero swallowed error counters into `buf` as `site=count ...`.
/// Returns an empty slice when all counters are zero.
pub fn formatNonZero(buf: []u8) []const u8 {
    var pos: usize = 0;
    inline for (@typeInfo(Site).@"enum".fields) |f| {
        const c = counters[f.value].load(.monotonic);
        if (c > 0) {
            const prefix = if (pos > 0) " " else "";
            const part = std.fmt.bufPrint(buf[pos..], "{s}{s}={d}", .{ prefix, f.name, c }) catch return buf[0..pos];
            pos += part.len;
        }
    }
    return buf[0..pos];
}

test "swallowed: worker drive counter accumulates" {
    const before = count(.worker_drive);
    note(.worker_drive);
    try std.testing.expectEqual(before + 1, count(.worker_drive));
    var buf: [256]u8 = undefined;
    const summary = formatNonZero(&buf);
    try std.testing.expect(std.mem.indexOf(u8, summary, "worker_drive=") != null);
    try std.testing.expect(totalCount() >= before + 1);
}
