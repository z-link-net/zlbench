//! HTTP/3 响应解析：QPACK 头部块解码 + trailers / Content-Length / 204·304 语义校验。
//!
//! 从 engine/http3.zig 拆出（原文件 1549 行）。本结构体不引用 Http3Conn 的任何成员，
//! 只依赖 std 与 qpack，是三条 HTTP 数据通路里最容易独立的一块。
const std = @import("std");
pub const qpack = @import("../../proto/qpack.zig");
pub const qpack_dyn = @import("../../proto/qpack_dyn.zig");

pub const H3ResponseParser = struct {
    const State = enum { frame_type, frame_length, payload };
    const MAX_HEADER_BLOCK = 16 * 1024;
    const INLINE_HEADER_CAP = 2048;

    state: State = .frame_type,
    varint: [8]u8 = undefined,
    varint_have: usize = 0,
    varint_need: usize = 0,
    frame_type: u64 = 0,
    frame_remaining: u64 = 0,
    inline_header: [INLINE_HEADER_CAP]u8 = undefined,
    heap_header: ?[]u8 = null,
    header_len: usize = 0,
    final_status: u16 = 0,
    seen_trailers: bool = false,
    content_length: ?u64 = null,
    data_bytes: u64 = 0,

    pub fn feed(self: *H3ResponseParser, bytes: []const u8, fin: bool, allocator: std.mem.Allocator) !?u16 {
        return self.feedWithDyn(bytes, fin, allocator, null);
    }

    pub fn feedWithDyn(self: *H3ResponseParser, bytes: []const u8, fin: bool, allocator: std.mem.Allocator, dyn_table: ?*qpack_dyn.DynTable) !?u16 {
        var i: usize = 0;
        while (i < bytes.len) {
            switch (self.state) {
                .frame_type, .frame_length => {
                    const byte = bytes[i];
                    i += 1;
                    if (self.varint_have == 0) self.varint_need = @as(usize, 1) << @intCast(byte >> 6);
                    self.varint[self.varint_have] = byte;
                    self.varint_have += 1;
                    if (self.varint_have == self.varint_need) {
                        const value = decodeQuicVarint(self.varint[0..self.varint_need]);
                        self.varint_have = 0;
                        if (self.state == .frame_type) {
                            self.frame_type = value;
                            self.state = .frame_length;
                        } else {
                            if (self.frame_type == 0x00 and (self.final_status == 0 or self.seen_trailers)) return error.InvalidHttp3DataOrder;
                            if (self.frame_type == 0x00 and self.final_status == 204) return error.InvalidHttp3DataOrder;
                            if (self.frame_type == 0x00) {
                                if (value > std.math.maxInt(u64) - self.data_bytes) return error.ResponseBodyTooLarge;
                                self.data_bytes += value;
                            }
                            self.frame_remaining = value;
                            self.header_len = 0;
                            if (self.isForbiddenRequestStreamFrame()) return error.ForbiddenHttp3ControlFrame;
                            if (value == 0) {
                                try self.finishFrame(allocator, dyn_table);
                                self.state = .frame_type;
                            } else {
                                self.state = .payload;
                            }
                        }
                    }
                },
                .payload => {
                    if (self.frame_type == 0x00) {
                        // DATA 帧：批量跳步跳过载荷，消除逐字节状态机开销
                        const avail = bytes.len - i;
                        const take = @min(avail, @as(usize, @intCast(@min(self.frame_remaining, std.math.maxInt(usize)))));
                        self.frame_remaining -= take;
                        i += take;
                        if (self.frame_remaining == 0) {
                            try self.finishFrame(allocator, dyn_table);
                            self.state = .frame_type;
                        }
                    } else {
                        const byte = bytes[i];
                        i += 1;
                        if (self.frame_type == 0x01) {
                            try self.appendHeaderByte(byte, allocator);
                        }
                        self.frame_remaining -= 1;
                        if (self.frame_remaining == 0) {
                            try self.finishFrame(allocator, dyn_table);
                            self.state = .frame_type;
                        }
                    }
                },
            }
        }
        if (!fin) return null;
        if (self.state != .frame_type or self.varint_have != 0 or self.final_status == 0) return error.IncompleteHttp3Response;
        if (self.content_length) |expected| {
            if (expected != self.data_bytes) return error.ContentLengthMismatch;
        }
        return self.final_status;
    }

    fn finishFrame(self: *H3ResponseParser, allocator: std.mem.Allocator, dyn_table: ?*qpack_dyn.DynTable) !void {
        if (self.frame_type == 0x00) return;
        if (self.frame_type != 0x01) return;
        if (self.seen_trailers) return error.InvalidHttp3HeadersOrder;
        const decoded = try qpack.Qpack.decodeResponseHeadersWithDyn(self.headerSlice(), allocator, dyn_table);
        const status = decoded.status orelse {
            if (self.final_status != 0 and decoded.content_length == null) {
                self.seen_trailers = true;
                return;
            }
            return error.MissingStatus;
        };
        if (status >= 100 and status < 200) {
            if (self.final_status != 0) return error.InvalidHttp3HeadersOrder;
            if (status == 101) return error.InvalidStatus;
            if (decoded.content_length != null) return error.InvalidStatus;
            return;
        }
        if (self.final_status != 0) return error.DuplicateFinalHeaders;
        if (status == 204 and decoded.content_length != null) return error.InvalidStatus;
        self.final_status = status;
        self.content_length = decoded.content_length;
    }

    fn isForbiddenRequestStreamFrame(self: *const H3ResponseParser) bool {
        return self.frame_type == 0x02 or self.frame_type == 0x03 or self.frame_type == 0x04 or
            self.frame_type == 0x05 or self.frame_type == 0x06 or self.frame_type == 0x07 or
            self.frame_type == 0x08 or self.frame_type == 0x09 or self.frame_type == 0x0d;
    }

    fn appendHeaderByte(self: *H3ResponseParser, byte: u8, allocator: std.mem.Allocator) !void {
        if (self.header_len == MAX_HEADER_BLOCK) return error.HeaderBlockTooLarge;
        if (self.header_len < INLINE_HEADER_CAP and self.heap_header == null) {
            self.inline_header[self.header_len] = byte;
            self.header_len += 1;
            return;
        }
        if (self.heap_header == null) {
            const h = try allocator.alloc(u8, INLINE_HEADER_CAP * 2);
            @memcpy(h[0..self.header_len], self.inline_header[0..self.header_len]);
            h[self.header_len] = byte;
            self.header_len += 1;
            self.heap_header = h;
            return;
        }
        var h = self.heap_header.?;
        if (self.header_len == h.len) {
            const next_capacity = @min(MAX_HEADER_BLOCK, h.len * 2);
            if (next_capacity <= h.len) return error.HeaderBlockTooLarge;
            h = try allocator.realloc(h, next_capacity);
            self.heap_header = h;
        }
        h[self.header_len] = byte;
        self.header_len += 1;
    }

    pub fn headerSlice(self: *const H3ResponseParser) []const u8 {
        if (self.heap_header) |h| return h[0..self.header_len];
        return self.inline_header[0..self.header_len];
    }

    pub fn deinit(self: *H3ResponseParser, allocator: std.mem.Allocator) void {
        if (self.heap_header) |h| {
            allocator.free(h);
            self.heap_header = null;
        }
        self.header_len = 0;
    }

    pub fn reset(self: *H3ResponseParser, allocator: std.mem.Allocator) void {
        self.deinit(allocator);
        self.state = .frame_type;
        self.varint_have = 0;
        self.varint_need = 0;
        self.frame_type = 0;
        self.frame_remaining = 0;
        self.final_status = 0;
        self.seen_trailers = false;
        self.content_length = null;
        self.data_bytes = 0;
    }

    fn decodeQuicVarint(bytes: []const u8) u64 {
        var value: u64 = bytes[0] & 0x3f;
        for (bytes[1..]) |byte| value = (value << 8) | byte;
        return value;
    }
};

test "parser: HTTP/3 response parser spans callbacks and requires complete headers" {
    var parser = H3ResponseParser{};
    defer parser.deinit(std.testing.allocator);
    try std.testing.expect((try parser.feed(&[_]u8{ 0x01, 0x03, 0x00 }, false, std.testing.allocator)) == null);
    try std.testing.expectEqual(@as(?u16, 200), try parser.feed(&[_]u8{ 0x00, 0xd9 }, true, std.testing.allocator));

    var incomplete = H3ResponseParser{};
    defer incomplete.deinit(std.testing.allocator);
    try std.testing.expectError(error.IncompleteHttp3Response, incomplete.feed(&[_]u8{ 0x01, 0x03, 0x00 }, true, std.testing.allocator));

    var data_first = H3ResponseParser{};
    defer data_first.deinit(std.testing.allocator);
    try std.testing.expectError(error.InvalidHttp3DataOrder, data_first.feed(&[_]u8{ 0x00, 0x01, 0xff }, false, std.testing.allocator));

    var control = H3ResponseParser{};
    defer control.deinit(std.testing.allocator);
    try std.testing.expectError(error.ForbiddenHttp3ControlFrame, control.feed(&[_]u8{ 0x04, 0x00 }, true, std.testing.allocator));

    var repeated = H3ResponseParser{};
    defer repeated.deinit(std.testing.allocator);
    try std.testing.expectError(error.DuplicateFinalHeaders, repeated.feed(&[_]u8{
        0x01, 0x03, 0x00, 0x00, 0xd9,
        0x01, 0x03, 0x00, 0x00, 0xd9,
    }, true, std.testing.allocator));

    var wrong_content_length = H3ResponseParser{};
    defer wrong_content_length.deinit(std.testing.allocator);
    try std.testing.expectError(error.ContentLengthMismatch, wrong_content_length.feed(&[_]u8{
        0x01, 0x06, 0x00, 0x00, 0xd9, 0x54, 0x01, '3',
        0x00, 0x01, 'x',
    }, true, std.testing.allocator));

    var valid_content_length = H3ResponseParser{};
    defer valid_content_length.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u16, 200), try valid_content_length.feed(&[_]u8{
        0x01, 0x06, 0x00, 0x00, 0xd9, 0x54, 0x01, '3',
        0x00, 0x03, 'x',  'y',  'z',
    }, true, std.testing.allocator));
}

test "parser: HTTP/3 response parser rejects reserved frames and 204 bodies" {
    for ([_]u8{ 0x02, 0x06, 0x08, 0x09 }) |frame_type| {
        var parser = H3ResponseParser{};
        defer parser.deinit(std.testing.allocator);
        try std.testing.expectError(error.ForbiddenHttp3ControlFrame, parser.feed(&[_]u8{ frame_type, 0x00 }, true, std.testing.allocator));
    }

    var content_length = H3ResponseParser{};
    defer content_length.deinit(std.testing.allocator);
    try std.testing.expectError(error.InvalidStatus, content_length.feed(&[_]u8{
        0x01, 0x07, 0x00, 0x00, 0xff, 0x01, 0x54, 0x01, '0',
    }, true, std.testing.allocator));

    var data = H3ResponseParser{};
    defer data.deinit(std.testing.allocator);
    try std.testing.expectError(error.InvalidHttp3DataOrder, data.feed(&[_]u8{
        0x01, 0x04, 0x00, 0x00, 0xff, 0x01,
        0x00, 0x01, 'x',
    }, true, std.testing.allocator));
}

test "parser: HTTP/3 informational headers and trailers cannot change final metadata" {
    var informational = H3ResponseParser{};
    defer informational.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u16, 200), try informational.feed(&[_]u8{
        0x01, 0x03, 0x00, 0x00, 0xd8,
        0x01, 0x03, 0x00, 0x00, 0xd9,
    }, true, std.testing.allocator));

    var informational_length = H3ResponseParser{};
    defer informational_length.deinit(std.testing.allocator);
    try std.testing.expectError(error.InvalidStatus, informational_length.feed(&[_]u8{
        0x01, 0x06, 0x00, 0x00, 0xd8, 0x54, 0x01, '1',
    }, true, std.testing.allocator));

    var trailer_length = H3ResponseParser{};
    defer trailer_length.deinit(std.testing.allocator);
    try std.testing.expectError(error.MissingStatus, trailer_length.feed(&[_]u8{
        0x01, 0x03, 0x00, 0x00, 0xd9,
        0x01, 0x05, 0x00, 0x00, 0x54,
        0x01, '0',
    }, true, std.testing.allocator));
}
