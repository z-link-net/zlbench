const std = @import("std");
pub const zlquic = @import("zlquic");
const hpack_huffman = zlquic.http3.huffman;

/// HTTP/2 HPACK 极速静态编码器与解析器 (RFC 7541)
/// 针对压测热路径进行常量级优化，零堆内存分配。
pub const Hpack = struct {
    /// 为 GET 请求快速生成紧凑的 HPACK 编码头块
    /// 包含:
    ///   :method GET (静态索引 2 -> 0x82)
    ///   :scheme https (静态索引 7 -> 0x87) 或 http (静态索引 6 -> 0x86)
    ///   :path / (静态索引 4 -> 0x84)
    ///   :authority <host> (静态名称索引 1, 无索引字面量)
    pub fn encodeGetRequest(buf: []u8, host: []const u8, path: []const u8, is_tls: bool) !usize {
        return encodeRequest(buf, "GET", host, path, is_tls, &.{}, 0);
    }

    /// 为通用 HTTP/2 请求生成紧凑的 HPACK 编码头块 (RFC 7541)
    /// 支持指定方法 (:method GET/POST/PUT 等)、自定义标头及 Content-Length
    pub fn encodeRequest(
        buf: []u8,
        method: []const u8,
        host: []const u8,
        path: []const u8,
        is_tls: bool,
        headers: []const []const u8,
        data_len: usize,
    ) !usize {
        var idx: usize = 0;

        // 1. :method
        if (std.ascii.eqlIgnoreCase(method, "GET")) {
            if (idx >= buf.len) return error.BufferTooSmall;
            buf[idx] = 0x82; // 静态索引 2 -> :method GET
            idx += 1;
        } else if (std.ascii.eqlIgnoreCase(method, "POST")) {
            if (idx >= buf.len) return error.BufferTooSmall;
            buf[idx] = 0x83; // 静态索引 3 -> :method POST
            idx += 1;
        } else {
            // 字面量带索引名称 (:method 静态索引 2)
            if (idx + 2 + method.len > buf.len) return error.BufferTooSmall;
            buf[idx] = 0x02;
            idx += 1;
            buf[idx] = @intCast(method.len);
            idx += 1;
            @memcpy(buf[idx .. idx + method.len], method);
            idx += method.len;
        }

        // 2. :scheme (https -> 0x87, http -> 0x86)
        if (idx >= buf.len) return error.BufferTooSmall;
        buf[idx] = if (is_tls) 0x87 else 0x86;
        idx += 1;

        // 3. :path
        if (std.mem.eql(u8, path, "/")) {
            // 静态索引 4 -> 0x84
            if (idx >= buf.len) return error.BufferTooSmall;
            buf[idx] = 0x84;
            idx += 1;
        } else {
            // 字面量路径: 0x04 (name index 4), length, string
            if (idx + 2 + path.len > buf.len) return error.BufferTooSmall;
            buf[idx] = 0x04;
            idx += 1;
            buf[idx] = @intCast(path.len);
            idx += 1;
            @memcpy(buf[idx .. idx + path.len], path);
            idx += path.len;
        }

        // 4. :authority <host> (名称索引 1 -> 0x01)
        if (idx + 2 + host.len > buf.len) return error.BufferTooSmall;
        buf[idx] = 0x01;
        idx += 1;
        buf[idx] = @intCast(host.len);
        idx += 1;
        @memcpy(buf[idx .. idx + host.len], host);
        idx += host.len;

        // 5. content-length (当且仅当包含请求体时添加)
        if (data_len > 0) {
            var cl_buf: [32]u8 = undefined;
            const cl_str = std.fmt.bufPrint(&cl_buf, "{d}", .{data_len}) catch return error.BufferTooSmall;
            const cl_name = "content-length";
            if (idx + 2 + cl_name.len + 1 + cl_str.len > buf.len) return error.BufferTooSmall;
            buf[idx] = 0x00;
            idx += 1;
            buf[idx] = @intCast(cl_name.len);
            idx += 1;
            @memcpy(buf[idx .. idx + cl_name.len], cl_name);
            idx += cl_name.len;
            buf[idx] = @intCast(cl_str.len);
            idx += 1;
            @memcpy(buf[idx .. idx + cl_str.len], cl_str);
            idx += cl_str.len;
        }

        // 6. 自定义用户请求标头
        for (headers) |hdr| {
            if (std.mem.indexOfScalar(u8, hdr, ':')) |colon| {
                const name = std.mem.trim(u8, hdr[0..colon], " \t");
                const val = std.mem.trim(u8, hdr[colon + 1 ..], " \t");
                if (name.len == 0) continue;
                if (idx + 2 + name.len + 1 + val.len > buf.len) return error.BufferTooSmall;
                buf[idx] = 0x00;
                idx += 1;
                buf[idx] = @intCast(name.len);
                idx += 1;
                for (name, 0..) |c, ci| {
                    buf[idx + ci] = std.ascii.toLower(c);
                }
                idx += name.len;
                buf[idx] = @intCast(val.len);
                idx += 1;
                @memcpy(buf[idx .. idx + val.len], val);
                idx += val.len;
            }
        }

        return idx;
    }

    /// 从响应头数据中规范解码 HTTP 状态码 (RFC 7541)
    /// 支持全量静态索引 (200, 204, 206, 304, 400, 404, 500) 以及
    /// 任意字面量状态码 (含明文 ASCII 与 Huffman 压缩，如 301, 302, 502, 503 等)。
    /// 严格跳过非状态头字段的字符串内容，避免误匹配。零堆内存分配。
    pub fn parseStatus(data: []const u8) u16 {
        var pos: usize = 0;
        while (pos < data.len) {
            const b = data[pos];
            if ((b & 0x80) != 0) {
                // 1. Indexed Header Field (§6.1): 7-bit prefix integer
                const res = decodePrefixedInteger(data, pos, 7) catch return 0;
                pos = res.next;
                switch (res.value) {
                    8 => return 200,
                    9 => return 204,
                    10 => return 206,
                    11 => return 304,
                    12 => return 400,
                    13 => return 404,
                    14 => return 500,
                    else => {},
                }
            } else if ((b & 0xc0) == 0x40) {
                // 2. Literal Header Field with Incremental Indexing (§6.2.1): 6-bit prefix integer
                const res = decodePrefixedInteger(data, pos, 6) catch return 0;
                pos = res.next;
                if (res.value == 0) {
                    // New Name string follows, then Value string
                    const name_res = decodeSmallString(data, pos) catch return 0;
                    pos = name_res.next;
                    const val_res = decodeSmallString(data, pos) catch return 0;
                    pos = val_res.next;
                    if (std.mem.eql(u8, name_res.slice(), ":status")) {
                        const s = parseStatusDigits(val_res.slice());
                        if (s != 0) return s;
                    }
                } else if (res.value >= 8 and res.value <= 14) {
                    // Indexed name for :status
                    const val_res = decodeSmallString(data, pos) catch return 0;
                    pos = val_res.next;
                    const s = parseStatusDigits(val_res.slice());
                    if (s != 0) return s;
                } else {
                    // Other indexed name, skip value string
                    pos = skipString(data, pos) catch return 0;
                }
            } else if ((b & 0xe0) == 0x20) {
                // 3. Dynamic Table Size Update (§6.3): 5-bit prefix integer
                const res = decodePrefixedInteger(data, pos, 5) catch return 0;
                pos = res.next;
            } else if ((b & 0xf0) == 0x00 or (b & 0xf0) == 0x10) {
                // 4. Literal Header Field without Indexing / Never Indexed (§6.2.2 & §6.2.3): 4-bit prefix integer
                const res = decodePrefixedInteger(data, pos, 4) catch return 0;
                pos = res.next;
                if (res.value == 0) {
                    const name_res = decodeSmallString(data, pos) catch return 0;
                    pos = name_res.next;
                    const val_res = decodeSmallString(data, pos) catch return 0;
                    pos = val_res.next;
                    if (std.mem.eql(u8, name_res.slice(), ":status")) {
                        const s = parseStatusDigits(val_res.slice());
                        if (s != 0) return s;
                    }
                } else if (res.value >= 8 and res.value <= 14) {
                    const val_res = decodeSmallString(data, pos) catch return 0;
                    pos = val_res.next;
                    const s = parseStatusDigits(val_res.slice());
                    if (s != 0) return s;
                } else {
                    pos = skipString(data, pos) catch return 0;
                }
            } else {
                return 0;
            }
        }
        return 0;
    }

    fn parseStatusDigits(val: []const u8) u16 {
        if (val.len == 3 and isAsciiDigits(val)) {
            const s = std.fmt.parseInt(u16, val, 10) catch return 0;
            if (s >= 100 and s <= 599) return s;
        }
        return 0;
    }

    const PrefixedInteger = struct { value: usize, next: usize };

    fn decodePrefixedInteger(data: []const u8, start: usize, prefix_bits: u4) !PrefixedInteger {
        if (start >= data.len or prefix_bits == 0 or prefix_bits > 8) return error.TruncatedHpack;
        const prefix_max: u8 = (@as(u8, 1) << @as(u3, @intCast(prefix_bits))) - 1;
        const prefix_value = data[start] & prefix_max;
        if (prefix_value < prefix_max) return .{ .value = prefix_value, .next = start + 1 };

        var pos = start + 1;
        var value: usize = prefix_max;
        var shift: usize = 0;
        while (pos < data.len) : (pos += 1) {
            const byte = data[pos];
            const part: usize = byte & 0x7f;
            if (shift >= @bitSizeOf(usize) or part > (std.math.maxInt(usize) - value) >> @intCast(shift)) return error.HpackIntegerOverflow;
            value += part << @intCast(shift);
            if ((byte & 0x80) == 0) return .{ .value = value, .next = pos + 1 };
            shift += 7;
        }
        return error.TruncatedHpack;
    }

    const StringResult = struct {
        buf: [32]u8 = undefined,
        len: usize = 0,
        next: usize,

        pub fn slice(self: *const StringResult) []const u8 {
            return self.buf[0..self.len];
        }
    };

    fn decodeSmallString(data: []const u8, start: usize) !StringResult {
        if (start >= data.len) return error.TruncatedHpack;
        const is_huffman = (data[start] & 0x80) != 0;
        const len_info = try decodePrefixedInteger(data, start, 7);
        const str_len = len_info.value;
        const str_start = len_info.next;
        if (str_start + str_len > data.len) return error.TruncatedHpack;
        const raw_bytes = data[str_start .. str_start + str_len];

        var res = StringResult{ .next = str_start + str_len };
        if (!is_huffman) {
            const cpy_len = @min(raw_bytes.len, res.buf.len);
            @memcpy(res.buf[0..cpy_len], raw_bytes[0..cpy_len]);
            res.len = cpy_len;
        } else {
            var fba = std.heap.FixedBufferAllocator.init(&res.buf);
            var list: std.ArrayListUnmanaged(u8) = .empty;
            hpack_huffman.decodeHuffman(raw_bytes, &list, fba.allocator()) catch return error.HuffmanFailed;
            res.len = list.items.len;
        }
        return res;
    }

    fn skipString(data: []const u8, start: usize) !usize {
        const len_info = try decodePrefixedInteger(data, start, 7);
        const end = len_info.next + len_info.value;
        if (end > data.len) return error.TruncatedHpack;
        return end;
    }

    fn isAsciiDigits(value: []const u8) bool {
        if (value.len == 0) return false;
        for (value) |byte| if (!std.ascii.isDigit(byte)) return false;
        return true;
    }
};

test "hpack: Hpack GET encoding" {
    var buf: [256]u8 = undefined;
    const len = try Hpack.encodeGetRequest(&buf, "192.168.2.148", "/", true);
    try std.testing.expect(len > 10);
    try std.testing.expectEqual(@as(u8, 0x82), buf[0]);
    try std.testing.expectEqual(@as(u8, 0x87), buf[1]);
    try std.testing.expectEqual(@as(u8, 0x84), buf[2]);

    const len_http = try Hpack.encodeGetRequest(&buf, "192.168.2.148", "/", false);
    try std.testing.expect(len_http > 10);
    try std.testing.expectEqual(@as(u8, 0x86), buf[1]);
}

test "hpack: Hpack parseStatus decodes static indexed status codes" {
    try std.testing.expectEqual(@as(u16, 200), Hpack.parseStatus(&[_]u8{0x88}));
    try std.testing.expectEqual(@as(u16, 204), Hpack.parseStatus(&[_]u8{0x89}));
    try std.testing.expectEqual(@as(u16, 206), Hpack.parseStatus(&[_]u8{0x8a}));
    try std.testing.expectEqual(@as(u16, 304), Hpack.parseStatus(&[_]u8{0x8b}));
    try std.testing.expectEqual(@as(u16, 400), Hpack.parseStatus(&[_]u8{0x8c}));
    try std.testing.expectEqual(@as(u16, 404), Hpack.parseStatus(&[_]u8{0x8d}));
    try std.testing.expectEqual(@as(u16, 500), Hpack.parseStatus(&[_]u8{0x8e}));
}

test "hpack: Hpack parseStatus decodes literal status with indexed name" {
    // 0x48 = Literal with incremental indexing, name index 8 (:status)
    // 0x03 = Raw string length 3
    // "302" = Status 302
    const data_302 = [_]u8{ 0x48, 0x03, '3', '0', '2' };
    try std.testing.expectEqual(@as(u16, 302), Hpack.parseStatus(&data_302));

    // 0x08 = Literal without indexing, name index 8 (:status)
    // 0x03 = Raw string length 3
    // "503" = Status 503
    const data_503 = [_]u8{ 0x08, 0x03, '5', '0', '3' };
    try std.testing.expectEqual(@as(u16, 503), Hpack.parseStatus(&data_503));
}

test "hpack: Hpack parseStatus ignores embedded 0x88 byte inside another header" {
    // 0x76 (index 54: server), raw string length 5: 't','e','s','t',0x88
    // then followed by :status 204 (0x89)
    const data = [_]u8{ 0x76, 0x05, 't', 'e', 's', 't', 0x88, 0x89 };
    // Should NOT match 200 from the embedded 0x88; should decode 204!
    try std.testing.expectEqual(@as(u16, 204), Hpack.parseStatus(&data));
}

test "hpack: Hpack encodeRequest with POST, headers, and content-length" {
    var buf: [512]u8 = undefined;
    const headers = [_][]const u8{ "Authorization: Bearer my-token", "X-Custom: 123" };
    const len = try Hpack.encodeRequest(&buf, "POST", "example.com", "/api/v1", true, &headers, 42);
    try std.testing.expect(len > 20);
    // :method POST -> 0x83
    try std.testing.expectEqual(@as(u8, 0x83), buf[0]);
    // :scheme https -> 0x87
    try std.testing.expectEqual(@as(u8, 0x87), buf[1]);
}
