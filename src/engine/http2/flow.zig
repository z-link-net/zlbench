//! HTTP/2 流控窗口记账与 WINDOW_UPDATE 发送。
//!
//! 从 engine/http2.zig 拆出：连接级与流级窗口的「已消费未回报」计数只在这里累加，
//! 攒到阈值才发帧，避免每收一个 DATA 就回一个 WINDOW_UPDATE 把发送带宽吃光。
const std = @import("std");
const http2 = @import("../http2.zig");
const Http2Conn = http2.Http2Conn;

/// 累计某流已消费的 DATA 字节（用于流级 flow control 回扩）
pub fn addStreamWindowConsumed(self: *Http2Conn, stream_id: u32, n: usize) void {
    for (self.stream_slots) |*slot| {
        if (slot.active and slot.stream_id == stream_id) {
            slot.wu_pending += n;
            return;
        }
    }
}

/// 将一个 WINDOW_UPDATE 帧写入 send_buf；空间不足返回 false（保留 pending 以待重试）
pub fn queueWindowUpdate(self: *Http2Conn, stream_id: u32, increment: u64) bool {
    if (increment == 0) return true;
    if (self.send_len + 13 > self.send_buf.len) return false;
    const inc: u32 = @intCast(@min(increment, @as(u64, 0x7FFFFFFF)));
    self.send_buf[self.send_len + 0] = 0x00;
    self.send_buf[self.send_len + 1] = 0x00;
    self.send_buf[self.send_len + 2] = 0x04; // Length: 4
    self.send_buf[self.send_len + 3] = 0x08; // Type: WINDOW_UPDATE
    self.send_buf[self.send_len + 4] = 0x00; // Flags: 0
    self.send_buf[self.send_len + 5] = @intCast((stream_id >> 24) & 0x7F);
    self.send_buf[self.send_len + 6] = @intCast((stream_id >> 16) & 0xFF);
    self.send_buf[self.send_len + 7] = @intCast((stream_id >> 8) & 0xFF);
    self.send_buf[self.send_len + 8] = @intCast(stream_id & 0xFF);
    self.send_buf[self.send_len + 9] = @intCast((inc >> 24) & 0x7F);
    self.send_buf[self.send_len + 10] = @intCast((inc >> 16) & 0xFF);
    self.send_buf[self.send_len + 11] = @intCast((inc >> 8) & 0xFF);
    self.send_buf[self.send_len + 12] = @intCast(inc & 0xFF);
    self.send_len += 13;
    return true;
}

/// 超过阈值时回扩连接级与流级窗口（RFC 7540 §6.9.1/§6.9.2），防止大响应体阻塞
pub fn trySendWindowUpdates(self: *Http2Conn) void {
    const THRESHOLD: u64 = 32768;
    if (self.conn_wu_pending >= THRESHOLD) {
        if (queueWindowUpdate(self, 0, self.conn_wu_pending)) {
            self.conn_wu_pending = 0;
        }
    }
    for (self.stream_slots) |*slot| {
        if (slot.active and slot.wu_pending >= THRESHOLD) {
            if (queueWindowUpdate(self, slot.stream_id, slot.wu_pending)) {
                slot.wu_pending = 0;
            }
        }
    }
}

test "flow: H2 WINDOW_UPDATE queued at threshold" {
    var conn = try Http2Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    conn.stream_slots[0].active = true;
    conn.stream_slots[0].stream_id = 1;
    conn.send_len = 0;
    conn.conn_wu_pending = 32768;
    addStreamWindowConsumed(&conn, 1, 32768);
    trySendWindowUpdates(&conn);
    // 连接级(stream 0) + 流级(stream 1) 各 13 字节 = 26
    try std.testing.expectEqual(@as(usize, 26), conn.send_len);
    // 连接级 WU 帧校验
    try std.testing.expectEqual(@as(u8, 0x04), conn.send_buf[2]); // length=4
    try std.testing.expectEqual(@as(u8, 0x08), conn.send_buf[3]); // type WINDOW_UPDATE
    try std.testing.expectEqual(@as(u8, 0x00), conn.send_buf[5]); // stream_id=0
    // increment 32768 = 0x00008000
    try std.testing.expectEqual(@as(u8, 0x00), conn.send_buf[9]);
    try std.testing.expectEqual(@as(u8, 0x80), conn.send_buf[11]);
    try std.testing.expectEqual(@as(u8, 0x00), conn.send_buf[12]);
    try std.testing.expectEqual(@as(u64, 0), conn.conn_wu_pending);
    try std.testing.expectEqual(@as(u64, 0), conn.stream_slots[0].wu_pending);
}

test "flow: H2 WINDOW_UPDATE below threshold not sent" {
    var conn = try Http2Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    conn.send_len = 0;
    conn.conn_wu_pending = 1000;
    trySendWindowUpdates(&conn);
    try std.testing.expectEqual(@as(usize, 0), conn.send_len);
    try std.testing.expectEqual(@as(u64, 1000), conn.conn_wu_pending);
}
