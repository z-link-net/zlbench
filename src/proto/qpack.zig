const std = @import("std");
pub const zlquic = @import("zlquic");
const qpack_decoder = zlquic.http3.qpack;
const qpack_huffman = zlquic.http3.huffman;

pub const DecodedResponseHeaders = struct {
    status: ?u16 = null,
    content_length: ?u64 = null,
};

/// HTTP/3 QPACK 极速静态表编码与响应状态探测 (RFC 9204)
pub const Qpack = struct {
    /// 编码标准 GET 请求为 QPACK 头块
    /// 结构:
    ///   - RIC = 0, Delta Base = 0 (2 字节: 0x00, 0x00)
    ///   - :method GET (静态索引 17 -> 0xc0 | 17 = 0xd1)
    ///   - :scheme https (静态索引 23 -> 0xc0 | 23 = 0xd7)
    ///   - :path / (静态索引 1 -> 0xc0 | 1 = 0xc1)
    ///   - :authority <host> (名称索引 0 -> 0x50, 长度, host 字符串)
    pub fn encodeGetRequest(buf: []u8, host: []const u8, path: []const u8) !usize {
        var idx: usize = 0;

        // 1. 前缀: RIC=0, Sign=0, Delta Base=0
        if (idx + 2 > buf.len) return error.BufferTooSmall;
        buf[idx] = 0x00;
        buf[idx + 1] = 0x00;
        idx += 2;

        // 2. :method GET -> 0xd1 (0xc0 | 17)
        if (idx >= buf.len) return error.BufferTooSmall;
        buf[idx] = 0xd1;
        idx += 1;

        // 3. :scheme https -> 0xd7 (0xc0 | 23)
        if (idx >= buf.len) return error.BufferTooSmall;
        buf[idx] = 0xd7;
        idx += 1;

        // 4. :path
        if (std.mem.eql(u8, path, "/")) {
            // 静态索引 1 -> 0xc1
            if (idx >= buf.len) return error.BufferTooSmall;
            buf[idx] = 0xc1;
            idx += 1;
        } else {
            // 名称引用索引 1 (:path)
            if (idx + 2 + path.len > buf.len) return error.BufferTooSmall;
            buf[idx] = 0x51; // 0x50 | 1
            idx += 1;
            buf[idx] = @intCast(path.len);
            idx += 1;
            @memcpy(buf[idx .. idx + path.len], path);
            idx += path.len;
        }

        // 5. :authority <host> (名称引用索引 0: :authority -> 0x50)
        if (idx + 2 + host.len > buf.len) return error.BufferTooSmall;
        buf[idx] = 0x50;
        idx += 1;
        buf[idx] = @intCast(host.len);
        idx += 1;
        @memcpy(buf[idx .. idx + host.len], host);
        idx += host.len;

        return idx;
    }

    /// 从响应头数据中快速探测 HTTP 状态码
    /// Decode a bounded response field section. Dynamic-table encodings are
    /// rejected because this benchmark client does not maintain a QPACK table.
    pub fn decodeStatus(data: []const u8, allocator: std.mem.Allocator) !u16 {
        const decoded = try decodeResponseHeaders(data, allocator);
        return decoded.status orelse error.MissingStatus;
    }

    pub fn decodeResponseHeaders(data: []const u8, allocator: std.mem.Allocator) !DecodedResponseHeaders {
        if (data.len < 2 or data[0] != 0 or data[1] != 0) return error.UnsupportedDynamicQpack;
        var pos: usize = 2;
        var backing: [32768]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&backing);
        const a = fixed.allocator();
        var headers: std.ArrayListUnmanaged(qpack_decoder.Header) = .empty;
        var owned: std.ArrayListUnmanaged([]const u8) = .empty;
        defer {
            for (owned.items) |str| a.free(str);
            headers.deinit(a);
            owned.deinit(a);
        }
        while (pos < data.len) {
            const b = data[pos];
            if ((b & 0xc0) == 0xc0) {
                const integer = try decodePrefixedInteger(data, pos, 6);
                pos = integer.next;
                if (integer.value >= qpack_decoder.STATIC_TABLE.len) return error.InvalidStaticIndex;
                const entry = qpack_decoder.STATIC_TABLE[integer.value];
                try headers.append(a, .{ .name = entry.name, .value = entry.value });
            } else if ((b & 0xd0) == 0x50) {
                const integer = try decodePrefixedInteger(data, pos, 4);
                pos = integer.next;
                if (integer.value >= qpack_decoder.STATIC_TABLE.len) return error.InvalidStaticIndex;
                const value = try decodeString(data, pos, 7, 0x80, a, &owned);
                pos = value.next;
                try headers.append(a, .{ .name = qpack_decoder.STATIC_TABLE[integer.value].name, .value = value.bytes });
            } else if ((b & 0xe0) == 0x20) {
                const name = try decodeString(data, pos, 3, 0x08, a, &owned);
                pos = name.next;
                const value = try decodeString(data, pos, 7, 0x80, a, &owned);
                pos = value.next;
                try headers.append(a, .{ .name = name.bytes, .value = value.bytes });
            } else {
                return error.UnsupportedDynamicQpack;
            }
        }
        var result = DecodedResponseHeaders{};
        var saw_regular = false;
        for (headers.items) |header| {
            if (std.mem.startsWith(u8, header.name, ":")) {
                if (saw_regular) return error.PseudoHeaderAfterRegular;
                if (!std.mem.eql(u8, header.name, ":status")) return error.InvalidPseudoHeader;
                if (result.status != null or header.value.len != 3 or !isAsciiDigits(header.value)) return error.InvalidStatus;
                const status = std.fmt.parseInt(u16, header.value, 10) catch return error.InvalidStatus;
                if (status < 100 or status > 599) return error.InvalidStatus;
                result.status = status;
            } else {
                saw_regular = true;
                if (std.ascii.eqlIgnoreCase(header.name, "content-length")) {
                    if (result.content_length != null) return error.DuplicateContentLength;
                    if (!isAsciiDigits(header.value)) return error.InvalidContentLength;
                    result.content_length = std.fmt.parseInt(u64, header.value, 10) catch return error.InvalidContentLength;
                }
            }
        }
        _ = allocator;
        return result;
    }

    const PrefixedInteger = struct { value: usize, next: usize };

    fn decodePrefixedInteger(data: []const u8, start: usize, prefix_bits: u4) !PrefixedInteger {
        if (start >= data.len or prefix_bits == 0 or prefix_bits > 8) return error.TruncatedQpack;
        const prefix_max: u8 = (@as(u8, 1) << @as(u3, @intCast(prefix_bits))) - 1;
        const prefix_value = data[start] & prefix_max;
        if (prefix_value < prefix_max) return .{ .value = prefix_value, .next = start + 1 };

        var pos = start + 1;
        var value: usize = prefix_max;
        var shift: usize = 0;
        while (pos < data.len) : (pos += 1) {
            const byte = data[pos];
            const part: usize = byte & 0x7f;
            if (shift >= @bitSizeOf(usize) or part > (std.math.maxInt(usize) - value) >> @intCast(shift)) return error.QpackIntegerOverflow;
            value += part << @intCast(shift);
            if ((byte & 0x80) == 0) return .{ .value = value, .next = pos + 1 };
            shift += 7;
        }
        return error.TruncatedQpack;
    }

    const DecodedString = struct { bytes: []const u8, next: usize };

    fn decodeString(data: []const u8, start: usize, prefix_bits: u4, huffman_mask: u8, allocator: std.mem.Allocator, owned: *std.ArrayListUnmanaged([]const u8)) !DecodedString {
        const encoded = try decodePrefixedInteger(data, start, prefix_bits);
        const is_huffman = (data[start] & huffman_mask) != 0;
        if (encoded.value > data.len - encoded.next) return error.TruncatedQpack;
        const raw = data[encoded.next .. encoded.next + encoded.value];
        if (!is_huffman) return .{ .bytes = raw, .next = encoded.next + encoded.value };
        const decoded = try qpack_huffman.decodeHuffmanAlloc(raw, allocator);
        try owned.append(allocator, decoded);
        return .{ .bytes = decoded, .next = encoded.next + encoded.value };
    }

    fn isAsciiDigits(value: []const u8) bool {
        if (value.len == 0) return false;
        for (value) |byte| if (!std.ascii.isDigit(byte)) return false;
        return true;
    }
};

test "Qpack GET encoding" {
    var buf: [256]u8 = undefined;
    const len = try Qpack.encodeGetRequest(&buf, "192.168.2.148", "/");
    try std.testing.expect(len > 5);
    try std.testing.expectEqual(@as(u8, 0x00), buf[0]);
    try std.testing.expectEqual(@as(u8, 0x00), buf[1]);
    try std.testing.expectEqual(@as(u8, 0xd1), buf[2]);
    try std.testing.expectEqual(@as(u8, 0xd7), buf[3]);
    try std.testing.expectEqual(@as(u8, 0xc1), buf[4]);

    try std.testing.expectEqual(@as(u16, 200), try Qpack.decodeStatus(&[_]u8{ 0, 0, 0xd9 }, std.testing.allocator));
    try std.testing.expectEqual(@as(u16, 503), try Qpack.decodeStatus(&[_]u8{ 0, 0, 0xdc }, std.testing.allocator));
    try std.testing.expectError(error.InvalidPseudoHeader, Qpack.decodeStatus(&[_]u8{ 0, 0, 0xc1 }, std.testing.allocator));
    try std.testing.expectError(error.UnsupportedDynamicQpack, Qpack.decodeStatus(&[_]u8{ 0, 1, 0xd9 }, std.testing.allocator));
}

test "QPACK literal custom name uses three-bit name length and Huffman value" {
    const block = [_]u8{
        0x00, 0x00,
        0xd9, // :status 200
        0x33, 'x', '-', 'h', // N=1, literal name length 3
        0x88, 0x60, 0x75, 0x99, 0x84, 0x24, 0x69, 0xb5, 0x1f, // Huffman "/api/status"
    };
    const decoded = try Qpack.decodeResponseHeaders(&block, std.testing.allocator);
    try std.testing.expectEqual(@as(?u16, 200), decoded.status);
}

test "QPACK static name reference accepts never-index bit and strict decimal fields" {
    const never_indexed_content_length = [_]u8{ 0x00, 0x00, 0x74, 0x01, '3' };
    const decoded = try Qpack.decodeResponseHeaders(&never_indexed_content_length, std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 3), decoded.content_length);

    const signed_content_length = [_]u8{ 0x00, 0x00, 0x54, 0x02, '+', '1' };
    try std.testing.expectError(error.InvalidContentLength, Qpack.decodeResponseHeaders(&signed_content_length, std.testing.allocator));
}
