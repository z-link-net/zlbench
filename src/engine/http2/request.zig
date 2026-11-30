//! HTTP/2 请求发送编排：开流填槽、DATA 帧切分、发送缓冲 flush。
//!
//! 从 engine/http2.zig 拆出。这一段是热路径：fillStreams 决定本轮开几条流，
//! writeDataFrames 按 MAX_FRAME_SIZE 与服务端窗口切 DATA，flushSend 处理半包与
//! 测量窗口截止后排空已提交的发送缓冲（槽位逐请求记时戳）。
const std = @import("std");
const http2 = @import("../http2.zig");
const Http2Conn = http2.Http2Conn;
const c = http2.c;
const metrics = http2.metrics;
const time = http2.time;
const slots = @import("slots.zig");
const StreamSlot = slots.StreamSlot;
const canOpenStream = slots.canOpenStream;
const prepareRequestSlotAt = slots.prepareRequestSlotAt;

/// 开启并发流填充管道：既开新流（HEADERS），也续传因流控/缓冲阻塞的请求体 DATA
pub fn fillStreams(self: *Http2Conn, m: *metrics.WorkerMetrics) void {
    if (self.state != .active) return;
    if (self.goaway) return;
    const data_len = if (self.data) |d| d.len else 0;
    for (self.stream_slots) |*slot| {
        const has_pending_data = slot.active and slot.data_sent < data_len;
        if (slot.active and !has_pending_data) continue;
        if (!slot.active) {
            // Stream ID limit (RFC 7540 §5.1.1): client stream IDs cannot exceed 2^31 - 1
            if (!canOpenStream(
                self.next_stream_id,
                self.active_stream_count,
                self.max_streams,
                self.send_len,
                self.hpack_req_len,
                self.send_buf.len,
            )) break;
            if (!m.tryAcquireRequest()) {
                if (!self.awaiting_rate) {
                    self.awaiting_rate = true;
                    m.awaiting_rate_count += 1;
                }
                break;
            }
            if (self.awaiting_rate) {
                self.awaiting_rate = false;
                m.awaiting_rate_count -= 1;
            }
            // Stamp each request at its own dispatch boundary. A slow previous
            // slot must not give later slots a pre-cutoff timestamp.
            const dispatch_ns = time.nanoTimestamp();
            const sched_ns = m.last_acquired_sched_ns;
            const stream_id = self.next_stream_id;
            if (!prepareRequestSlotAt(slot, stream_id, dispatch_ns, sched_ns, m)) {
                m.refundRequestTokens(1);
                break;
            }
            self.next_stream_id += 2; // 客户端只分配奇数流

            self.active_stream_count += 1;
            if (slot.measured) m.recordRequestSent(dispatch_ns, sched_ns);
            slot.win = self.srv_initial_window_size;
            slot.data_sent = 0;

            // 写入 HEADERS 帧（Length 24b / Type 0x01 / Flags）
            const payload_len = @as(u24, @intCast(self.hpack_req_len));
            self.send_buf[self.send_len + 0] = @intCast((payload_len >> 16) & 0xFF);
            self.send_buf[self.send_len + 1] = @intCast((payload_len >> 8) & 0xFF);
            self.send_buf[self.send_len + 2] = @intCast(payload_len & 0xFF);
            self.send_buf[self.send_len + 3] = 0x01;
            // 有 body 时仅 END_HEADERS (0x04)；无 body 时 END_STREAM | END_HEADERS (0x05)
            self.send_buf[self.send_len + 4] = if (data_len > 0) 0x04 else 0x05;
            self.send_buf[self.send_len + 5] = @intCast((stream_id >> 24) & 0x7F);
            self.send_buf[self.send_len + 6] = @intCast((stream_id >> 16) & 0xFF);
            self.send_buf[self.send_len + 7] = @intCast((stream_id >> 8) & 0xFF);
            self.send_buf[self.send_len + 8] = @intCast(stream_id & 0xFF);
            @memcpy(self.send_buf[self.send_len + 9 .. self.send_len + 9 + self.hpack_req_len], self.hpack_req_buf[0..self.hpack_req_len]);
            self.send_len += 9 + self.hpack_req_len;
        }
        // 续传/发送请求体：分帧、尊重 MAX_FRAME_SIZE 与流控窗口
        if (data_len > 0) {
            writeDataFrames(self, slot);
        }
    }
}

/// 按服务端声明的流控窗口与 MAX_FRAME_SIZE 分帧发送请求体 DATA
pub fn writeDataFrames(self: *Http2Conn, slot: *StreamSlot) void {
    const data_payload = self.data orelse return;
    const data_len = data_payload.len;
    while (slot.data_sent < data_len) {
        if (self.send_len + 9 > self.send_buf.len) return;
        const window = @min(self.srv_conn_window, slot.win);
        if (window == 0) return; // 流控阻塞，等待服务端 WINDOW_UPDATE
        const remaining = data_len - slot.data_sent;
        var frame_len: usize = @min(remaining, self.srv_max_frame_size);
        frame_len = @min(frame_len, @as(usize, @intCast(@min(window, @as(u64, std.math.maxInt(usize))))));
        // 缓冲余量不足时缩小帧长，避免数据被截断入队
        if (self.send_len + 9 + frame_len > self.send_buf.len) {
            const space = self.send_buf.len - (self.send_len + 9);
            if (space == 0) return;
            frame_len = @min(frame_len, space);
        }
        if (frame_len == 0) return;
        const is_last = slot.data_sent + frame_len == data_len;

        // DATA 帧头
        self.send_buf[self.send_len + 0] = @intCast((frame_len >> 16) & 0xFF);
        self.send_buf[self.send_len + 1] = @intCast((frame_len >> 8) & 0xFF);
        self.send_buf[self.send_len + 2] = @intCast(frame_len & 0xFF);
        self.send_buf[self.send_len + 3] = 0x00; // DATA
        self.send_buf[self.send_len + 4] = if (is_last) 0x01 else 0x00; // END_STREAM
        self.send_buf[self.send_len + 5] = @intCast((slot.stream_id >> 24) & 0x7F);
        self.send_buf[self.send_len + 6] = @intCast((slot.stream_id >> 16) & 0xFF);
        self.send_buf[self.send_len + 7] = @intCast((slot.stream_id >> 8) & 0xFF);
        self.send_buf[self.send_len + 8] = @intCast(slot.stream_id & 0xFF);
        @memcpy(self.send_buf[self.send_len + 9 .. self.send_len + 9 + frame_len], data_payload[slot.data_sent .. slot.data_sent + frame_len]);
        self.send_len += 9 + frame_len;

        slot.data_sent += frame_len;
        slot.win -= frame_len;
        self.srv_conn_window -= frame_len;
    }
}

pub fn flushSend(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
    while (self.send_pos < self.send_len) {
        // Already committed slots must finish writing during the bounded drain.
        const to_send = self.send_len - self.send_pos;
        const ptr = self.send_buf[self.send_pos..].ptr;

        const w: isize = if (self.ssl) |s|
            c.SSL_write(s, ptr, @intCast(to_send))
        else
            c.write(self.fd, ptr, to_send);

        if (w <= 0) {
            if (self.ssl) |s| {
                const err = c.SSL_get_error(s, @intCast(w));
                if (err == c.SSL_ERROR_WANT_WRITE) return false;
            } else {
                const err = std.c._errno().*;
                if (err == c.EAGAIN or err == c.EWOULDBLOCK) return false;
            }
            if (slots.hasMeasuredInflight(self)) m.recordReadWriteErrorAt(time.nanoTimestamp());
            self.cleanupWithReason(epoll_fd, .write_error);
            try self.startConnect(epoll_fd, m);
            return false;
        }
        self.send_pos += @intCast(w);
        m.recordBytesSentAt(@intCast(w), time.nanoTimestamp());
    }

    // 发送完毕，重置发送缓冲区
    self.send_pos = 0;
    self.send_len = 0;
    return true;
}

test "request: H2 slots use per-dispatch timestamps and stop at the window cutoff" {
    var m: metrics.WorkerMetrics = .{
        .measurement_active = true,
        .measurement_start_ns = 10,
        .measurement_end_ns = 30,
    };
    var preset = [_]StreamSlot{ .{}, .{}, .{} };
    try std.testing.expect(prepareRequestSlotAt(&preset[0], 1, 11, 11, &m));
    try std.testing.expect(prepareRequestSlotAt(&preset[1], 3, 20, 20, &m));
    try std.testing.expect(!prepareRequestSlotAt(&preset[2], 5, 30, 30, &m));
    try std.testing.expectEqual(@as(u64, 11), preset[0].start_ns);
    try std.testing.expectEqual(@as(u64, 20), preset[1].start_ns);
    try std.testing.expect(preset[0].measured and preset[1].measured);
    try std.testing.expect(!preset[2].active);

    var conn = try Http2Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    conn.send_buf[0] = 0xaa;
    conn.send_len = 1;
    conn.stream_slots[0] = preset[0];
    conn.active_stream_count = 1;
    var pipe_fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.pipe(&pipe_fds));
    defer _ = c.close(pipe_fds[0]);
    conn.fd = pipe_fds[1];
    var expired = metrics.WorkerMetrics{
        .measurement_active = true,
        .measurement_start_ns = 1,
        .measurement_end_ns = 2,
        .requests_sent = 1,
    };
    const flushed = try flushSend(&conn, -1, &expired);
    try std.testing.expect(flushed);
    try std.testing.expectEqual(@as(usize, 0), conn.send_len);
    try std.testing.expectEqual(@as(usize, 0), conn.send_pos);
    try std.testing.expect(conn.stream_slots[0].active);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 1), c.read(pipe_fds[0], &byte, 1));
    try std.testing.expectEqual(@as(u8, 0xaa), byte[0]);
}

test "request: H2 DATA frames respect MAX_FRAME_SIZE and flow control windows" {
    const body = [_]u8{'b'} ** 20000;
    var conn = try Http2Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, null, "/", "127.0.0.1", 2);
    defer conn.deinit();
    conn.data = &body;
    conn.srv_max_frame_size = 16384;
    conn.srv_conn_window = 65535;
    const slot = &conn.stream_slots[0];
    slot.* = .{
        .stream_id = 1,
        .start_ns = 1,
        .sched_ns = 1,
        .active = true,
        .measured = true,
        .win = conn.srv_initial_window_size,
        .data_sent = 0,
    };
    conn.send_len = 0;
    // 单次调用循环发送直到 body 全部入队：20000 = 16384(首帧) + 3616(末帧)
    writeDataFrames(&conn, slot);
    try std.testing.expectEqual(@as(usize, 20000), slot.data_sent);
    try std.testing.expectEqual(@as(u64, 65535 - 20000), conn.srv_conn_window);
    try std.testing.expectEqual(@as(u64, 65535 - 20000), slot.win);
    // 2 帧各自带 9B 帧头：20000 + 18
    try std.testing.expectEqual(@as(usize, 20000 + 18), conn.send_len);
    // 首帧长度 = MAX_FRAME_SIZE
    try std.testing.expectEqual(@as(u8, 0x00), conn.send_buf[3]); // type DATA
    try std.testing.expectEqual(@as(u24, 16384), (@as(u24, conn.send_buf[0]) << 16) | (@as(u24, conn.send_buf[1]) << 8) | @as(u24, conn.send_buf[2]));
    // 末帧（偏移 9+16384）带 END_STREAM 且长度正确
    const last_hdr = 9 + 16384;
    try std.testing.expectEqual(@as(u8, 0x01), conn.send_buf[last_hdr + 4]);
    try std.testing.expectEqual(@as(u24, 3616), (@as(u24, conn.send_buf[last_hdr]) << 16) | (@as(u24, conn.send_buf[last_hdr + 1]) << 8) | @as(u24, conn.send_buf[last_hdr + 2]));
}

test "request: H2 DATA blocked at zero flow control window" {
    var conn = try Http2Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, null, "/", "127.0.0.1", 2);
    defer conn.deinit();
    conn.data = "payload";
    const slot = &conn.stream_slots[0];
    slot.* = .{
        .stream_id = 1,
        .start_ns = 1,
        .sched_ns = 1,
        .active = true,
        .measured = true,
        .win = 0,
        .data_sent = 0,
    };
    conn.send_len = 0;
    writeDataFrames(&conn, slot);
    try std.testing.expectEqual(@as(usize, 0), slot.data_sent);
    try std.testing.expectEqual(@as(usize, 0), conn.send_len);
}
