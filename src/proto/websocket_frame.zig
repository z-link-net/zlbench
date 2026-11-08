const std = @import("std");

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
};

pub const FrameHeader = struct {
    fin: bool = true,
    opcode: Opcode = .text,
    masked: bool = true,
    payload_len: u64 = 0,
    mask_key: [4]u8 = [_]u8{ 0, 0, 0, 0 },
};

const time = @import("../stats/time.zig");

const c = @cImport({
    @cInclude("openssl/rand.h");
});

pub fn getRandomBytes(buf: []u8) void {
    if (c.RAND_bytes(buf.ptr, @intCast(buf.len)) != 1) {
        var seed: u64 = time.nanoTimestamp();
        for (buf) |*b| {
            seed = seed *% 6364136223846793005 +% 1;
            b.* = @as(u8, @truncate(seed >> 32));
        }
    }
}

pub const WEBSOCKET_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// 生成随机 Sec-WebSocket-Key (16 字节随机数的 Base64 编码)
pub fn generateSecWebSocketKey() [24]u8 {
    var raw: [16]u8 = undefined;
    getRandomBytes(&raw);
    var out: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &raw);
    return out;
}

/// 计算 Sec-WebSocket-Accept 期望值: Base64(SHA1(Sec-WebSocket-Key + GUID))
pub fn computeSecWebSocketAccept(key: []const u8, out_buf: *[28]u8) void {
    var sha1 = std.crypto.hash.Sha1.init(.{});
    sha1.update(key);
    sha1.update(WEBSOCKET_GUID);
    var digest: [20]u8 = undefined;
    sha1.final(&digest);
    _ = std.base64.standard.Encoder.encode(out_buf, &digest);
}

/// 客户端编码 WebSocket 数据帧 (带 4 字节随机 Mask 掩码)
pub fn encodeFrame(header: FrameHeader, payload: []const u8, out: []u8) !usize {
    var offset: usize = 0;
    if (out.len < 14 + payload.len) return error.BufferTooSmall;

    // Byte 0: FIN + Opcode
    const byte0: u8 = (if (header.fin) @as(u8, 0x80) else 0) | @intFromEnum(header.opcode);
    out[offset] = byte0;
    offset += 1;

    // Byte 1: Mask bit (client frame must be masked = 0x80) + payload len indicator
    const mask_bit: u8 = if (header.masked) 0x80 else 0;
    if (payload.len < 126) {
        out[offset] = mask_bit | @as(u8, @intCast(payload.len));
        offset += 1;
    } else if (payload.len <= 0xFFFF) {
        out[offset] = mask_bit | 126;
        offset += 1;
        out[offset] = @as(u8, @intCast((payload.len >> 8) & 0xFF));
        out[offset + 1] = @as(u8, @intCast(payload.len & 0xFF));
        offset += 2;
    } else {
        out[offset] = mask_bit | 127;
        offset += 1;
        const len_be = std.mem.nativeToBig(u64, payload.len);
        @memcpy(out[offset .. offset + 8], std.mem.asBytes(&len_be));
        offset += 8;
    }

    // 4 字节 Masking Key
    var mask_key = header.mask_key;
    if (header.masked) {
        if (std.mem.allEqual(u8, &mask_key, 0)) {
            getRandomBytes(&mask_key);
        }
        @memcpy(out[offset .. offset + 4], &mask_key);
        offset += 4;
    }

    // Payload 数据异或掩码
    if (header.masked) {
        for (payload, 0..) |b, i| {
            out[offset + i] = b ^ mask_key[i % 4];
        }
    } else {
        @memcpy(out[offset .. offset + payload.len], payload);
    }
    offset += payload.len;

    return offset;
}

/// 解析服务端返回的 WebSocket 数据帧头部
pub fn decodeFrameHeader(data: []const u8) !?struct { header: FrameHeader, header_len: usize } {
    if (data.len < 2) return null; // 数据不足

    const fin = (data[0] & 0x80) != 0;
    const opcode_raw = data[0] & 0x0F;
    const opcode: Opcode = @enumFromInt(opcode_raw);
    const masked = (data[1] & 0x80) != 0;
    const len_indicator = data[1] & 0x7F;

    var offset: usize = 2;
    var payload_len: u64 = 0;

    if (len_indicator < 126) {
        payload_len = len_indicator;
    } else if (len_indicator == 126) {
        if (data.len < offset + 2) return null;
        payload_len = (@as(u64, data[offset]) << 8) | @as(u64, data[offset + 1]);
        offset += 2;
    } else {
        if (data.len < offset + 8) return null;
        const slice = data[offset .. offset + 8];
        const be_val: u64 = std.mem.readInt(u64, slice[0..8], .big);
        payload_len = be_val;
        offset += 8;
    }

    var mask_key = [_]u8{ 0, 0, 0, 0 };
    if (masked) {
        if (data.len < offset + 4) return null;
        @memcpy(&mask_key, data[offset .. offset + 4]);
        offset += 4;
    }

    return .{
        .header = FrameHeader{
            .fin = fin,
            .opcode = opcode,
            .masked = masked,
            .payload_len = payload_len,
            .mask_key = mask_key,
        },
        .header_len = offset,
    };
}

test "websocket_frame: WebSocket Key and Accept computation" {
    // RFC 6455 官方标准测试用例:
    // Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==
    // Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    var accept: [28]u8 = undefined;
    computeSecWebSocketAccept(key, &accept);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &accept);
}

test "websocket_frame: WebSocket frame encode and decode" {
    const payload = "Hello, ZLBench WebSocket Engine!";
    var out: [256]u8 = undefined;

    const header = FrameHeader{
        .fin = true,
        .opcode = .text,
        .masked = true,
        .payload_len = payload.len,
        .mask_key = [_]u8{ 0x12, 0x34, 0x56, 0x78 },
    };

    const encoded_len = try encodeFrame(header, payload, &out);
    try std.testing.expect(encoded_len > payload.len);

    const decoded = (try decodeFrameHeader(out[0..encoded_len])).?;
    try std.testing.expect(decoded.header.fin);
    try std.testing.expectEqual(Opcode.text, decoded.header.opcode);
    try std.testing.expectEqual(payload.len, decoded.header.payload_len);
    try std.testing.expect(decoded.header.masked);

    // 验证解掩码还原原文
    const payload_slice = out[decoded.header_len .. decoded.header_len + payload.len];
    var unmasked: [128]u8 = undefined;
    for (payload_slice, 0..) |b, i| {
        unmasked[i] = b ^ decoded.header.mask_key[i % 4];
    }
    try std.testing.expectEqualStrings(payload, unmasked[0..payload.len]);
}
