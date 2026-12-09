//! 无堆分配的 Protobuf 编解码原语，供 gRPC 使用。
const std = @import("std");

pub const WireType = enum(u3) {
    varint = 0,
    fixed64 = 1,
    length_delimited = 2,
    start_group = 3, // 已废弃
    end_group = 4, // 已废弃
    fixed32 = 5,
};

/// 纯 Zig 原生无堆分配 Protobuf 序列化与反序列化工具
pub const ProtoWriter = struct {
    buf: []u8,
    offset: usize = 0,

    pub fn init(buf: []u8) ProtoWriter {
        return .{ .buf = buf, .offset = 0 };
    }

    pub fn getWritten(self: *const ProtoWriter) []const u8 {
        return self.buf[0..self.offset];
    }

    /// 写入 Tag = (field_number << 3) | wire_type
    pub fn writeTag(self: *ProtoWriter, field_number: u29, wire_type: WireType) !void {
        const tag: u32 = (@as(u32, field_number) << 3) | @intFromEnum(wire_type);
        try self.writeVarint(tag);
    }

    /// 写入可变长无符号整数 Varint
    pub fn writeVarint(self: *ProtoWriter, value: u64) !void {
        var v = value;
        while (v >= 0x80) {
            if (self.offset >= self.buf.len) return error.BufferOverflow;
            self.buf[self.offset] = @as(u8, @intCast(v & 0x7F)) | 0x80;
            self.offset += 1;
            v >>= 7;
        }
        if (self.offset >= self.buf.len) return error.BufferOverflow;
        self.buf[self.offset] = @as(u8, @intCast(v & 0x7F));
        self.offset += 1;
    }

    /// 写入 Varint 字段 (int32, int64, uint32, bool, enum)
    pub fn writeVarintField(self: *ProtoWriter, field_number: u29, value: u64) !void {
        try self.writeTag(field_number, .varint);
        try self.writeVarint(value);
    }

    /// 写入字符串字段 (string / WireType 2)
    pub fn writeStringField(self: *ProtoWriter, field_number: u29, str: []const u8) !void {
        try self.writeTag(field_number, .length_delimited);
        try self.writeVarint(str.len);
        if (self.offset + str.len > self.buf.len) return error.BufferOverflow;
        @memcpy(self.buf[self.offset .. self.offset + str.len], str);
        self.offset += str.len;
    }

    /// 写入字节切片字段 (bytes / WireType 2)
    pub fn writeBytesField(self: *ProtoWriter, field_number: u29, bytes: []const u8) !void {
        try self.writeStringField(field_number, bytes);
    }

    /// 写入 32 位固定长度字段 (float, fixed32)
    pub fn writeFixed32Field(self: *ProtoWriter, field_number: u29, value: u32) !void {
        try self.writeTag(field_number, .fixed32);
        if (self.offset + 4 > self.buf.len) return error.BufferOverflow;
        const le = std.mem.nativeToLittle(u32, value);
        @memcpy(self.buf[self.offset .. self.offset + 4], std.mem.asBytes(&le));
        self.offset += 4;
    }

    /// 写入 64 位固定长度字段 (double, fixed64)
    pub fn writeFixed64Field(self: *ProtoWriter, field_number: u29, value: u64) !void {
        try self.writeTag(field_number, .fixed64);
        if (self.offset + 8 > self.buf.len) return error.BufferOverflow;
        const le = std.mem.nativeToLittle(u64, value);
        @memcpy(self.buf[self.offset .. self.offset + 8], std.mem.asBytes(&le));
        self.offset += 8;
    }
};

/// 纯 Zig Protobuf 反序列化 Reader
pub const ProtoReader = struct {
    data: []const u8,
    offset: usize = 0,

    pub fn init(data: []const u8) ProtoReader {
        return .{ .data = data, .offset = 0 };
    }

    pub fn hasMore(self: *const ProtoReader) bool {
        return self.offset < self.data.len;
    }

    pub fn readVarint(self: *ProtoReader) !u64 {
        var result: u64 = 0;
        var shift: u6 = 0;
        while (self.offset < self.data.len) {
            const b = self.data[self.offset];
            self.offset += 1;
            result |= @as(u64, b & 0x7F) << shift;
            if ((b & 0x80) == 0) return result;
            shift += 7;
            if (shift >= 64) return error.InvalidVarint;
        }
        return error.UnexpectedEof;
    }

    pub fn readTag(self: *ProtoReader) !struct { field_number: u29, wire_type: WireType } {
        const tag = try self.readVarint();
        const wire_type_raw = @as(u3, @intCast(tag & 0x07));
        const field_number = @as(u29, @intCast(tag >> 3));
        const wire_type: WireType = @enumFromInt(wire_type_raw);
        return .{ .field_number = field_number, .wire_type = wire_type };
    }

    pub fn readLengthDelimited(self: *ProtoReader) ![]const u8 {
        const len = try self.readVarint();
        if (self.offset + len > self.data.len) return error.UnexpectedEof;
        const slice = self.data[self.offset .. self.offset + len];
        self.offset += len;
        return slice;
    }
};

/// gRPC 标准 5-Byte 消息头封包: Compressed-Flag (1B) + Length (4B Big-Endian)
pub fn encodeGrpcMessage(payload: []const u8, out: []u8) !usize {
    if (out.len < 5 + payload.len) return error.BufferOverflow;
    out[0] = 0x00; // 0x00 = 未压缩
    const len_be = std.mem.nativeToBig(u32, @intCast(payload.len));
    @memcpy(out[1..5], std.mem.asBytes(&len_be));
    @memcpy(out[5 .. 5 + payload.len], payload);
    return 5 + payload.len;
}

/// gRPC 5-Byte 消息头解包
pub fn decodeGrpcMessage(data: []const u8) !?struct { compressed: bool, payload: []const u8, total_len: usize } {
    if (data.len < 5) return null;
    const compressed = (data[0] != 0);
    const msg_len: u32 = std.mem.readInt(u32, data[1..5], .big);
    if (data.len < 5 + msg_len) return null;
    return .{
        .compressed = compressed,
        .payload = data[5 .. 5 + msg_len],
        .total_len = 5 + msg_len,
    };
}

test "protobuf: Protobuf encoding and decoding" {
    var buf: [256]u8 = undefined;
    var writer = ProtoWriter.init(&buf);

    // 字段 1: 用户 ID = 10086
    try writer.writeVarintField(1, 10086);
    // 字段 2: 用户名 = "zlbench_developer"
    try writer.writeStringField(2, "zlbench_developer");
    // 字段 3: 是否激活 = true
    try writer.writeVarintField(3, 1);

    const serialized = writer.getWritten();
    try std.testing.expect(serialized.len > 0);

    var reader = ProtoReader.init(serialized);

    var parsed_uid: u64 = 0;
    var parsed_name: []const u8 = "";
    var parsed_active: bool = false;

    while (reader.hasMore()) {
        const tag = try reader.readTag();
        switch (tag.field_number) {
            1 => parsed_uid = try reader.readVarint(),
            2 => parsed_name = try reader.readLengthDelimited(),
            3 => parsed_active = (try reader.readVarint()) != 0,
            else => return error.UnexpectedField,
        }
    }

    try std.testing.expectEqual(@as(u64, 10086), parsed_uid);
    try std.testing.expectEqualStrings("zlbench_developer", parsed_name);
    try std.testing.expect(parsed_active);
}

test "protobuf: gRPC 5-byte message envelope framing" {
    const raw_proto = "\x08\x96\x01"; // Varint field 1 = 150
    var framed: [64]u8 = undefined;

    const framed_len = try encodeGrpcMessage(raw_proto, &framed);
    try std.testing.expectEqual(@as(usize, 5 + 3), framed_len);
    try std.testing.expectEqual(@as(u8, 0x00), framed[0]); // uncompressed
    try std.testing.expectEqual(@as(u8, 0x03), framed[4]); // len = 3

    const decoded = (try decodeGrpcMessage(framed[0..framed_len])).?;
    try std.testing.expect(!decoded.compressed);
    try std.testing.expectEqualStrings(raw_proto, decoded.payload);
}
