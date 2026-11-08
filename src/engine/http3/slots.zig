//! HTTP/3 stream slot 的准备 / 回收 / 完成记账。
//!
//! 从 engine/http3.zig 拆出：Http3Conn 主体与 ngtcp2 回调两侧都要按同一套语义操作槽位
//! （FIN 与 stream_close 可能重复触发终态），集中在此避免记账逻辑各写一遍。
const std = @import("std");
pub const metrics = @import("../../stats/metrics.zig");
pub const parser_mod = @import("parser.zig");
const H3ResponseParser = parser_mod.H3ResponseParser;

pub const StreamSlot = struct {
    stream_id: i64 = -1,
    start_ns: u64 = 0,
    sched_ns: u64 = 0,
    active: bool = false,
    measured: bool = false,
    recv_offset: u64 = 0,
    // 该流已送入 ngtcp2 的请求流字节数（HEADERS+DATA 前缀+body，见 req_stream）
    offered: usize = 0,
    response: H3ResponseParser = .{},
};

pub fn countPendingRequests(slots: []const StreamSlot, request_len: usize) usize {
    var count: usize = 0;
    for (slots) |slot| if (slot.active and slot.offered < request_len) {
        count += 1;
    };
    return count;
}

test "slots: a full slot with no offered bytes remains eligible for retry" {
    const slots = [_]StreamSlot{
        .{ .active = true, .offered = 0 },
        .{ .active = true, .offered = 3 },
        .{ .active = true, .offered = 8 },
        .{ .active = false, .offered = 0 },
    };
    try std.testing.expectEqual(@as(usize, 2), countPendingRequests(&slots, 8));
}

pub fn prepareStreamSlot(slot: *StreamSlot, stream_id: i64, start_ns: u64, sched_ns: u64, measured: bool, allocator: std.mem.Allocator) void {
    slot.response.reset(allocator);
    slot.stream_id = stream_id;
    slot.start_ns = start_ns;
    slot.sched_ns = sched_ns;
    slot.active = true;
    slot.measured = measured;
    slot.recv_offset = 0;
    slot.offered = 0;
}

pub fn retireStreamSlot(slot: *StreamSlot, allocator: std.mem.Allocator) void {
    slot.active = false;
    slot.measured = false;
    slot.recv_offset = 0;
    slot.response.deinit(allocator);
}

pub fn completeStreamSlot(slot: *StreamSlot, status: u16, now: u64, m: *metrics.WorkerMetrics, allocator: std.mem.Allocator) bool {
    if (!slot.active) return false;
    if (slot.measured) {
        const latency_ns = now - slot.start_ns;
        const latency_co_ns = if (slot.sched_ns > 0 and now >= slot.sched_ns) now - slot.sched_ns else latency_ns;
        if (status == 0) {
            m.recordFailureAtWithCo(latency_ns, latency_co_ns, now);
        } else {
            m.recordCompletionAtWithCo(status, latency_ns, latency_co_ns, now);
        }
    }
    retireStreamSlot(slot, allocator);
    return true;
}

test "slots: HTTP/3 reused stream slot resets response parser and receive offset" {
    var slot = StreamSlot{};
    prepareStreamSlot(&slot, 0, 10, 10, true, std.testing.allocator);
    slot.recv_offset = 123;
    retireStreamSlot(&slot, std.testing.allocator);
    prepareStreamSlot(&slot, 4, 20, 20, false, std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 0), slot.recv_offset);
    try std.testing.expect(!slot.measured);
    try std.testing.expectEqual(@as(?u16, 200), try slot.response.feed(&[_]u8{ 0x01, 0x03, 0x00, 0x00, 0xd9 }, true, std.testing.allocator));
    retireStreamSlot(&slot, std.testing.allocator);
}

test "slots: HTTP/3 FIN and close duplicate terminal callback counts once" {
    var slot = StreamSlot{};
    prepareStreamSlot(&slot, 0, 10, 10, true, std.testing.allocator);
    var m = metrics.WorkerMetrics{ .measurement_active = true };
    try std.testing.expect(completeStreamSlot(&slot, 200, 20, &m, std.testing.allocator));
    try std.testing.expect(!completeStreamSlot(&slot, 0, 21, &m, std.testing.allocator));
    try std.testing.expectEqual(@as(u64, 1), m.requests_completed);
    try std.testing.expectEqual(@as(u64, 0), m.requests_failed);
    try std.testing.expectEqual(@as(u64, 1), m.latency.count);
}
