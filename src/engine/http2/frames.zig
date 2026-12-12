//! HTTP/2 帧解码与流终态：SETTINGS/HEADERS/DATA/GOAWAY 分派、状态与完成回收。
//!
//! 从 engine/http2.zig 拆出。收帧侧唯一的指标出口是 completeStream，GOAWAY 后停止
//! 开新流但不算错误，这两条语义与调度器耦合最紧，独立成文件便于逐帧审阅。
const std = @import("std");
const http2 = @import("../http2.zig");
const Http2Conn = http2.Http2Conn;
const hpack = http2.hpack;
const metrics = http2.metrics;
const time = http2.time;
const flow = @import("flow.zig");
const request = @import("request.zig");

pub fn processFrames(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) !void {
    _ = epoll_fd;
    var offset: usize = 0;

    while (offset + 9 <= self.recv_len) {
        const frame_header = self.recv_buf[offset .. offset + 9];
        const length = (@as(usize, frame_header[0]) << 16) | (@as(usize, frame_header[1]) << 8) | @as(usize, frame_header[2]);
        const frame_type = frame_header[3];
        const flags = frame_header[4];
        const stream_id = (@as(u32, frame_header[5] & 0x7F) << 24) |
            (@as(u32, frame_header[6]) << 16) |
            (@as(u32, frame_header[7]) << 8) |
            @as(u32, frame_header[8]);

        if (offset + 9 + length > self.recv_len) {
            // 帧数据未全部到达，等待后续读取
            break;
        }

        const payload = self.recv_buf[offset + 9 .. offset + 9 + length];
        offset += 9 + length;

        // 处理各类型帧
        switch (frame_type) {
            0x04 => {
                // SETTINGS 帧: 若非 ACK 则解析服务端参数并回复 SETTINGS ACK
                if ((flags & 0x01) == 0) {
                    var p_idx: usize = 0;
                    while (p_idx + 6 <= payload.len) : (p_idx += 6) {
                        const id = (@as(u16, payload[p_idx]) << 8) | @as(u16, payload[p_idx + 1]);
                        const val = (@as(u32, payload[p_idx + 2]) << 24) |
                            (@as(u32, payload[p_idx + 3]) << 16) |
                            (@as(u32, payload[p_idx + 4]) << 8) |
                            @as(u32, payload[p_idx + 5]);
                        if (id == 0x03) { // SETTINGS_MAX_CONCURRENT_STREAMS
                            if (val > 0) {
                                self.max_streams = @min(self.max_streams, @as(usize, @intCast(val)));
                            }
                        } else if (id == 0x02) { // SETTINGS_INITIAL_WINDOW_SIZE
                            // 服务端调整流级发送窗口：对已开流按增量调整（RFC 7540 §6.5.2）
                            const delta = @as(i64, @intCast(val)) - @as(i64, @intCast(self.srv_initial_window_size));
                            self.srv_initial_window_size = val;
                            if (delta != 0) {
                                for (self.stream_slots) |*slot| {
                                    if (slot.active) {
                                        if (delta > 0) {
                                            slot.win +|= @intCast(delta);
                                        } else if (slot.win > @as(u64, @intCast(-delta))) {
                                            slot.win -= @intCast(-delta);
                                        } else {
                                            slot.win = 0;
                                        }
                                    }
                                }
                            }
                        } else if (id == 0x05) { // SETTINGS_MAX_FRAME_SIZE
                            const v = @max(@as(u32, 16384), @min(val, 16777215));
                            self.srv_max_frame_size = v;
                        }
                    }
                    // 写入 9B SETTINGS ACK
                    if (self.send_len + 9 <= self.send_buf.len) {
                        const ack = [_]u8{ 0x00, 0x00, 0x00, 0x04, 0x01, 0x00, 0x00, 0x00, 0x00 };
                        @memcpy(self.send_buf[self.send_len .. self.send_len + 9], &ack);
                        self.send_len += 9;
                    }
                }
            },
            0x06 => {
                // PING 帧：非 ACK 时必须回 PING ACK（回显 8B payload）
                if ((flags & 0x01) == 0 and length == 8) {
                    if (self.send_len + 9 + 8 <= self.send_buf.len) {
                        self.send_buf[self.send_len + 0] = 0x00;
                        self.send_buf[self.send_len + 1] = 0x00;
                        self.send_buf[self.send_len + 2] = 0x08;
                        self.send_buf[self.send_len + 3] = 0x06; // PING
                        self.send_buf[self.send_len + 4] = 0x01; // ACK
                        self.send_buf[self.send_len + 5] = 0x00;
                        self.send_buf[self.send_len + 6] = 0x00;
                        self.send_buf[self.send_len + 7] = 0x00;
                        self.send_buf[self.send_len + 8] = 0x00;
                        @memcpy(self.send_buf[self.send_len + 9 .. self.send_len + 17], payload[0..8]);
                        self.send_len += 17;
                    }
                }
            },
            0x03 => {
                // RST_STREAM：保存对端错误码与当时是否已收到响应状态码。
                const error_code = if (payload.len >= 4)
                    (@as(u32, payload[0]) << 24) | (@as(u32, payload[1]) << 16) |
                        (@as(u32, payload[2]) << 8) | @as(u32, payload[3])
                else
                    std.math.maxInt(u32);
                if (self.diag_enabled) {
                    const code_index = if (error_code < self.diag_rst_codes.len) error_code else self.diag_rst_codes.len - 1;
                    self.diag_rst_codes[code_index] += 1;
                    if (streamStatus(self, stream_id) == 0) self.diag_rst_without_status += 1;
                }
                completeStream(self, stream_id, &.{}, m, .rst_stream);
            },
            0x08 => {
                // WINDOW_UPDATE：服务端回扩发送窗口，解锁请求体续传（RFC 7540 §6.9）
                if (length >= 4) {
                    const increment = (@as(u64, payload[0] & 0x7F) << 24) |
                        (@as(u64, payload[1]) << 16) |
                        (@as(u64, payload[2]) << 8) |
                        @as(u64, payload[3]);
                    if (stream_id == 0) {
                        self.srv_conn_window +|= increment;
                    } else {
                        for (self.stream_slots) |*slot| {
                            if (slot.active and slot.stream_id == stream_id) {
                                slot.win +|= increment;
                                break;
                            }
                        }
                    }
                }
            },
            0x01 => {
                // HEADERS 帧
                const end_headers = (flags & 0x04) != 0;
                const end_stream = (flags & 0x01) != 0;
                if (!end_headers) {
                    // 头块未完成，缓冲等待 CONTINUATION
                    if (self.pending_hdr_len == 0 and
                        self.pending_hdr_len + payload.len <= self.pending_hdr_buf.len)
                    {
                        @memcpy(self.pending_hdr_buf[0..payload.len], payload);
                        self.pending_hdr_len = payload.len;
                        self.pending_hdr_stream = stream_id;
                        self.pending_hdr_end_stream = end_stream;
                    }
                } else {
                    var hdr_payload = payload;
                    // 若存在前序拼接，合并 CONTINUATION 数据
                    if (self.pending_hdr_len > 0 and self.pending_hdr_stream == stream_id) {
                        if (self.pending_hdr_len + payload.len <= self.pending_hdr_buf.len) {
                            @memcpy(self.pending_hdr_buf[self.pending_hdr_len .. self.pending_hdr_len + payload.len], payload);
                            self.pending_hdr_len += payload.len;
                            hdr_payload = self.pending_hdr_buf[0..self.pending_hdr_len];
                        }
                        self.pending_hdr_len = 0;
                        self.pending_hdr_stream = 0;
                    }
                    setStreamStatus(self, stream_id, hpack.Hpack.parseStatus(hdr_payload));
                    if (end_stream) {
                        completeStream(self, stream_id, hdr_payload, m, .headers);
                    }
                }
            },
            0x09 => {
                // CONTINUATION 帧：追加到挂起的头块
                if (self.pending_hdr_len > 0 and self.pending_hdr_stream == stream_id) {
                    if (self.pending_hdr_len + payload.len <= self.pending_hdr_buf.len) {
                        @memcpy(self.pending_hdr_buf[self.pending_hdr_len .. self.pending_hdr_len + payload.len], payload);
                        self.pending_hdr_len += payload.len;
                    }
                    if ((flags & 0x04) != 0) {
                        // 头块完成
                        const combined = self.pending_hdr_buf[0..self.pending_hdr_len];
                        setStreamStatus(self, self.pending_hdr_stream, hpack.Hpack.parseStatus(combined));
                        if (self.pending_hdr_end_stream) {
                            completeStream(self, self.pending_hdr_stream, combined, m, .continuation);
                        }
                        self.pending_hdr_len = 0;
                        self.pending_hdr_stream = 0;
                        self.pending_hdr_end_stream = false;
                    }
                }
            },
            0x00 => {
                // DATA 帧：累计 flow control 已消费字节并尝试回扩窗口
                self.conn_wu_pending += length;
                flow.addStreamWindowConsumed(self, stream_id, length);
                flow.trySendWindowUpdates(self);
                // 检查 END_STREAM 标志位 (0x01)
                if ((flags & 0x01) != 0) {
                    // 该流完整收包！
                    completeStream(self, stream_id, payload, m, .data);
                }
            },
            0x07 => {
                // GOAWAY：服务端要求停止新建流；等在途流完结后优雅重连（不记错误）
                self.goaway = true;
            },
            else => {},
        }
    }

    // 移走已解析的数据
    if (offset > 0) {
        const remaining = self.recv_len - offset;
        if (remaining > 0) {
            std.mem.copyForwards(u8, self.recv_buf[0..remaining], self.recv_buf[offset .. offset + remaining]);
        }
        self.recv_len = remaining;
    }
}

pub fn setStreamStatus(self: *Http2Conn, stream_id: u32, status: u16) void {
    for (self.stream_slots) |*slot| {
        if (slot.active and slot.stream_id == stream_id) {
            slot.last_status = status;
            return;
        }
    }
}

fn streamStatus(self: *Http2Conn, stream_id: u32) u16 {
    for (self.stream_slots) |slot| {
        if (slot.active and slot.stream_id == stream_id) return slot.last_status;
    }
    return 0;
}

pub fn completeStream(self: *Http2Conn, stream_id: u32, payload: []const u8, m: *metrics.WorkerMetrics, source: http2.CompletionSource) void {
    const now = time.nanoTimestamp();
    for (self.stream_slots) |*slot| {
        if (slot.active and slot.stream_id == stream_id) {
            slot.active = false;
            self.active_stream_count -= 1;

            const lat = now - slot.start_ns;
            const lat_co = if (slot.sched_ns > 0 and now >= slot.sched_ns) now - slot.sched_ns else lat;
            // 优先用 HEADERS 解析的状态码；缺失则回退到 payload 探测
            const status = if (slot.last_status != 0) slot.last_status else hpack.Hpack.parseStatus(payload);
            if (status == 0 and self.diag_enabled) {
                switch (source) {
                    .rst_stream => {},
                    .headers => self.diag_missing_status_headers += 1,
                    .continuation => self.diag_missing_status_continuation += 1,
                    .data => self.diag_missing_status_data += 1,
                }
            }
            slot.last_status = 0;
            slot.wu_pending = 0; // 流关闭，无需再扩该流窗口
            if (slot.measured) {
                if (status == 0) {
                    m.recordFailureAtWithCo(lat, lat_co, now);
                } else {
                    m.recordCompletionAtWithCo(status, lat, lat_co, now);
                }
            }
            slot.measured = false;
            return;
        }
    }
}

test "frames: H2 GOAWAY stops new streams without error" {
    var conn = try Http2Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, null, "/", "127.0.0.1", 4);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    // 构造 GOAWAY 帧：Length=8, Type=0x07, Stream=0, last_stream_id=1, error_code=0
    const goaway = [_]u8{ 0x00, 0x00, 0x08, 0x07, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00 };
    @memcpy(conn.recv_buf[0..goaway.len], &goaway);
    conn.recv_len = goaway.len;
    try processFrames(&conn, -1, &m);
    try std.testing.expect(conn.goaway);
    // GOAWAY 后不得新建流
    const before = conn.active_stream_count;
    request.fillStreams(&conn, &m);
    try std.testing.expectEqual(before, conn.active_stream_count);
    try std.testing.expectEqual(@as(u64, 0), m.requests_sent);
}

test "frames: H2 WINDOW_UPDATE unlocks blocked DATA resume" {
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
        .win = 65535,
        .data_sent = 0,
    };
    conn.send_len = 0;
    conn.srv_conn_window = 0; // 阻塞在连接级窗口
    request.writeDataFrames(&conn, slot);
    try std.testing.expectEqual(@as(usize, 0), slot.data_sent);
    // 服务端 WINDOW_UPDATE（stream 0）：连接级 +100
    const wu = [_]u8{ 0x00, 0x00, 0x04, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x64 };
    @memcpy(conn.recv_buf[0..wu.len], &wu);
    conn.recv_len = wu.len;
    var m: metrics.WorkerMetrics = .{};
    try processFrames(&conn, -1, &m);
    try std.testing.expectEqual(@as(u64, 100), conn.srv_conn_window);
    request.writeDataFrames(&conn, slot);
    try std.testing.expectEqual(@as(usize, 7), slot.data_sent);
    try std.testing.expectEqual(@as(u8, 0x01), conn.send_buf[4]); // END_STREAM
    try std.testing.expectEqual(@as(u64, 100 - 7), conn.srv_conn_window);
}
