const std = @import("std");

/// 响应头解码的临时区：threadlocal 复用，避免每个响应都在栈上压 32KB 帧。
/// 只在单线程内同步使用（worker 一线程一个，回调不重入）。
threadlocal var resp_backing: [32768]u8 = undefined;
pub const zlquic = @import("zlquic");
const qpack_decoder = zlquic.http3.qpack;
const qpack_huffman = zlquic.http3.huffman;
pub const qpack_dyn = @import("qpack_dyn.zig");

/// Write an RFC 9204 prefixed integer, including continuation bytes when the
/// value does not fit in the first octet's prefix.
fn writePrefixedInteger(buf: []u8, idx: *usize, prefix_bits: u4, first_byte: u8, value: usize) !void {
    const max_value: usize = (@as(usize, 1) << prefix_bits) - 1;
    if (idx.* >= buf.len) return error.BufferTooSmall;
    if (value < max_value) {
        buf[idx.*] = first_byte | @as(u8, @intCast(value));
        idx.* += 1;
        return;
    }

    buf[idx.*] = first_byte | @as(u8, @intCast(max_value));
    idx.* += 1;
    var remaining = value - max_value;
    while (remaining >= 128) {
        if (idx.* >= buf.len) return error.BufferTooSmall;
        buf[idx.*] = @as(u8, @intCast(remaining & 0x7f)) | 0x80;
        idx.* += 1;
        remaining >>= 7;
    }
    if (idx.* >= buf.len) return error.BufferTooSmall;
    buf[idx.*] = @intCast(remaining);
    idx.* += 1;
}

fn writeString(buf: []u8, idx: *usize, value: []const u8) !void {
    try writePrefixedInteger(buf, idx, 7, 0, value.len);
    if (value.len > buf.len - idx.*) return error.BufferTooSmall;
    @memcpy(buf[idx.* .. idx.* + value.len], value);
    idx.* += value.len;
}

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
        return encodeRequest(buf, "GET", host, path, &.{}, 0);
    }

    /// 为通用 HTTP/3 请求生成紧凑的 QPACK 头块 (RFC 9204)
    /// 支持指定方法 (:method GET/POST/PUT 等)、自定义标头及 Content-Length
    pub fn encodeRequest(
        buf: []u8,
        method: []const u8,
        host: []const u8,
        path: []const u8,
        headers: []const []const u8,
        data_len: usize,
    ) !usize {
        var idx: usize = 0;

        // 1. 前缀: RIC=0, Sign=0, Delta Base=0 (2 字节)
        if (idx + 2 > buf.len) return error.BufferTooSmall;
        buf[idx] = 0x00;
        buf[idx + 1] = 0x00;
        idx += 2;

        // 2. :method
        // RFC 9204 QPACK 静态表:
        // 17: GET (0xc0 | 17 = 0xd1)
        // 20: POST (0xc0 | 20 = 0xd4)
        // 16: DELETE (0xc0 | 16 = 0xd0)
        // 18: HEAD (0xc0 | 18 = 0xd2)
        // 22: PUT (0xc0 | 22 = 0xd6)
        if (std.ascii.eqlIgnoreCase(method, "GET")) {
            if (idx >= buf.len) return error.BufferTooSmall;
            buf[idx] = 0xd1;
            idx += 1;
        } else if (std.ascii.eqlIgnoreCase(method, "POST")) {
            if (idx >= buf.len) return error.BufferTooSmall;
            buf[idx] = 0xd4;
            idx += 1;
        } else {
            // Literal with name reference 15 (:method -> 0x50 | 15 = 0x5f)
            try writePrefixedInteger(buf, &idx, 4, 0x50, 15);
            try writeString(buf, &idx, method);
        }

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
            try writePrefixedInteger(buf, &idx, 4, 0x50, 1);
            try writeString(buf, &idx, path);
        }

        // 5. :authority <host> (名称引用索引 0: :authority -> 0x50)
        try writePrefixedInteger(buf, &idx, 4, 0x50, 0);
        try writeString(buf, &idx, host);

        // 6. content-length (当且仅当包含请求体时添加)
        if (data_len > 0) {
            var cl_buf: [32]u8 = undefined;
            const cl_str = std.fmt.bufPrint(&cl_buf, "{d}", .{data_len}) catch return error.BufferTooSmall;
            // 静态表索引 4: content-length (0x54)
            try writePrefixedInteger(buf, &idx, 4, 0x50, 4);
            try writeString(buf, &idx, cl_str);
        }

        // 7. 自定义请求标头
        for (headers) |hdr| {
            if (std.mem.indexOfScalar(u8, hdr, ':')) |colon| {
                const name = std.mem.trim(u8, hdr[0..colon], " \t");
                const val = std.mem.trim(u8, hdr[colon + 1 ..], " \t");
                if (name.len == 0) continue;
                // Literal Header Field with Literal Name (0x20)
                try writePrefixedInteger(buf, &idx, 3, 0x20, name.len);
                if (name.len > buf.len - idx) return error.BufferTooSmall;
                for (name, 0..) |c, ci| {
                    buf[idx + ci] = std.ascii.toLower(c);
                }
                idx += name.len;
                try writeString(buf, &idx, val);
            }
        }

        return idx;
    }

    /// 从响应头数据中快速探测 HTTP 状态码
    /// Decode a bounded response field section. Dynamic-table encodings are
    /// supported when a DynTable is provided; otherwise rejected.
    pub fn decodeStatus(data: []const u8, allocator: std.mem.Allocator) !u16 {
        const decoded = try decodeResponseHeaders(data, allocator);
        return decoded.status orelse error.MissingStatus;
    }

    pub fn decodeResponseHeaders(data: []const u8, allocator: std.mem.Allocator) !DecodedResponseHeaders {
        return decodeResponseHeadersWithDyn(data, allocator, null);
    }

    fn isNeededHeader(name: []const u8) bool {
        return std.mem.eql(u8, name, ":status") or std.ascii.eqlIgnoreCase(name, "content-length");
    }

    fn applyHeader(result: *DecodedResponseHeaders, saw_regular: *bool, name: []const u8, value: []const u8) !void {
        if (std.mem.startsWith(u8, name, ":")) {
            if (saw_regular.*) return error.PseudoHeaderAfterRegular;
            if (!std.mem.eql(u8, name, ":status")) return error.InvalidPseudoHeader;
            if (result.status != null or value.len != 3 or !isAsciiDigits(value)) return error.InvalidStatus;
            const status = std.fmt.parseInt(u16, value, 10) catch return error.InvalidStatus;
            if (status < 100 or status > 599) return error.InvalidStatus;
            result.status = status;
        } else {
            saw_regular.* = true;
            if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                if (result.content_length != null) return error.DuplicateContentLength;
                if (!isAsciiDigits(value)) return error.InvalidContentLength;
                result.content_length = std.fmt.parseInt(u64, value, 10) catch return error.InvalidContentLength;
            }
        }
    }

    fn skipString(data: []const u8, start: usize, prefix_bits: u4) !usize {
        const encoded = try decodePrefixedInteger(data, start, prefix_bits);
        if (encoded.value > data.len - encoded.next) return error.TruncatedQpack;
        return encoded.next + encoded.value;
    }

    /// 解码响应头块，可选地使用 QPACK 动态表。
    /// 当 dyn_table 为 null 时，遇到动态表索引返回 error.UnsupportedDynamicQpack（保持向后兼容）。
    /// 当 dyn_table 非 null 时，处理动态表索引引用和带动态名称引用的字面编码。
    pub fn decodeResponseHeadersWithDyn(
        data: []const u8,
        allocator: std.mem.Allocator,
        dyn_table: ?*qpack_dyn.DynTable,
    ) !DecodedResponseHeaders {
        if (data.len < 2) return error.IncompleteHeaderBlock;
        // 解码 Required Insert Count (RFC 9204 §4.5.1)
        const ric_res = try qpack_dyn.DynTable.decodeRequiredInsertCount(data);
        // 跳过 Delta Base（第2字节区段，可能带 varint 续接）
        const delta_base_res = try decodePrefixedInteger(data, ric_res.next, 7);
        var pos: usize = delta_base_res.next;

        // 若 RIC > 0 但无 DynTable，拒绝（保持向后兼容）
        if (ric_res.ric > 0 and dyn_table == null) return error.UnsupportedDynamicQpack;
        // 若有 DynTable 但 KIC < RIC，表示头块被阻塞，需等待 encoder stream 追上
        if (dyn_table) |dt| {
            if (!dt.canDecode(ric_res.ric)) return error.QpackBlocked;
        }

        var fixed = std.heap.FixedBufferAllocator.init(&resp_backing);
        const a = fixed.allocator();
        var owned: std.ArrayListUnmanaged([]const u8) = .empty;
        defer {
            for (owned.items) |str| a.free(str);
            owned.deinit(a);
        }

        var result = DecodedResponseHeaders{};
        var saw_regular = false;

        while (pos < data.len) {
            const b = data[pos];
            if ((b & 0xc0) == 0xc0) {
                // Indexed Field Line - Static (11Txxxxx, T=1)
                const integer = try decodePrefixedInteger(data, pos, 6);
                pos = integer.next;
                if (integer.value >= qpack_decoder.STATIC_TABLE.len) return error.InvalidStaticIndex;
                const entry = qpack_decoder.STATIC_TABLE[integer.value];
                try applyHeader(&result, &saw_regular, entry.name, entry.value);
            } else if ((b & 0xd0) == 0x50) {
                // Literal Field Line with Name Reference - Static (0101xxxx)
                const integer = try decodePrefixedInteger(data, pos, 4);
                pos = integer.next;
                if (integer.value >= qpack_decoder.STATIC_TABLE.len) return error.InvalidStaticIndex;
                const name = qpack_decoder.STATIC_TABLE[integer.value].name;
                if (isNeededHeader(name)) {
                    const value = try decodeString(data, pos, 7, 0x80, a, &owned);
                    pos = value.next;
                    try applyHeader(&result, &saw_regular, name, value.bytes);
                } else {
                    pos = try skipString(data, pos, 7);
                    saw_regular = true;
                }
            } else if ((b & 0xe0) == 0x20) {
                // Literal Field Line without Name Reference (001xxxxx)
                const name = try decodeString(data, pos, 3, 0x08, a, &owned);
                pos = name.next;
                if (isNeededHeader(name.bytes)) {
                    const value = try decodeString(data, pos, 7, 0x80, a, &owned);
                    pos = value.next;
                    try applyHeader(&result, &saw_regular, name.bytes, value.bytes);
                } else {
                    pos = try skipString(data, pos, 7);
                    if (!std.mem.startsWith(u8, name.bytes, ":")) saw_regular = true;
                }
            } else if ((b & 0xc0) == 0x80) {
                // Indexed Field Line - Dynamic (10xxxxxx) — 需要动态表
                if (dyn_table == null) return error.UnsupportedDynamicQpack;
                const integer = try decodePrefixedInteger(data, pos, 6);
                pos = integer.next;
                const entry = dyn_table.?.lookup(integer.value) orelse return error.InvalidDynamicIndex;
                try applyHeader(&result, &saw_regular, entry.name, entry.value);
            } else if ((b & 0xf0) == 0x40) {
                // Literal Field Line with Name Reference - Dynamic (0100xxxx)
                if (dyn_table == null) return error.UnsupportedDynamicQpack;
                const integer = try decodePrefixedInteger(data, pos, 4);
                pos = integer.next;
                const entry = dyn_table.?.lookup(integer.value) orelse return error.InvalidDynamicIndex;
                if (isNeededHeader(entry.name)) {
                    const value = try decodeString(data, pos, 7, 0x80, a, &owned);
                    pos = value.next;
                    try applyHeader(&result, &saw_regular, entry.name, value.bytes);
                } else {
                    pos = try skipString(data, pos, 7);
                    saw_regular = true;
                }
            } else {
                return error.UnsupportedDynamicQpack;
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

test "qpack: Qpack GET encoding" {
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
    // 动态表索引 (10xxxxxx) 在无 DynTable 时被拒绝
    try std.testing.expectError(error.UnsupportedDynamicQpack, Qpack.decodeStatus(&[_]u8{ 0, 0, 0x80 }, std.testing.allocator));
}

test "qpack: QPACK literal custom name uses three-bit name length and Huffman value" {
    const block = [_]u8{
        0x00, 0x00,
        0xd9, // :status 200
        0x33, 'x', '-', 'h', // N=1, literal name length 3
        0x88, 0x60, 0x75, 0x99, 0x84, 0x24, 0x69, 0xb5, 0x1f, // Huffman "/api/status"
    };
    const decoded = try Qpack.decodeResponseHeaders(&block, std.testing.allocator);
    try std.testing.expectEqual(@as(?u16, 200), decoded.status);
}

test "qpack: QPACK static name reference accepts never-index bit and strict decimal fields" {
    const never_indexed_content_length = [_]u8{ 0x00, 0x00, 0x74, 0x01, '3' };
    const decoded = try Qpack.decodeResponseHeaders(&never_indexed_content_length, std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, 3), decoded.content_length);

    const signed_content_length = [_]u8{ 0x00, 0x00, 0x54, 0x02, '+', '1' };
    try std.testing.expectError(error.InvalidContentLength, Qpack.decodeResponseHeaders(&signed_content_length, std.testing.allocator));
}

test "qpack: Qpack encodeRequest with POST, headers, and content-length" {
    var buf: [512]u8 = undefined;
    const headers = [_][]const u8{ "Authorization: Bearer test", "X-Custom: val" };
    const len = try Qpack.encodeRequest(&buf, "POST", "example.com", "/api/v1", &headers, 128);
    try std.testing.expect(len > 15);
    // prefix
    try std.testing.expectEqual(@as(u8, 0x00), buf[0]);
    try std.testing.expectEqual(@as(u8, 0x00), buf[1]);
    // :method POST -> 0xd4
    try std.testing.expectEqual(@as(u8, 0xd4), buf[2]);
    // :scheme https -> 0xd7
    try std.testing.expectEqual(@as(u8, 0xd7), buf[3]);
}

test "qpack: QPACK encodes large literal lengths with prefixed integer continuations" {
    const large_value = [_]u8{'v'} ** 1024;
    const header = try std.fmt.allocPrint(std.testing.allocator, "x-padding: {s}", .{large_value[0..]});
    defer std.testing.allocator.free(header);

    var buf: [2048]u8 = undefined;
    const len = try Qpack.encodeRequest(&buf, "GET", "example.com", "/", &.{header}, 0);
    // Fixed request prefix and authority occupy 18 bytes for these inputs.
    // The name length is 7 + 2; the value length is 127 + (1 | 0x80) + 7.
    try std.testing.expectEqual(@as(usize, 1056), len);
    const name_len_pos = 18;
    try std.testing.expectEqual(@as(u8, 0x27), buf[name_len_pos]);
    try std.testing.expectEqual(@as(u8, 0x02), buf[name_len_pos + 1]);
    try std.testing.expectEqualStrings("x-padding", buf[name_len_pos + 2 .. name_len_pos + 11]);
    const value_len_pos = name_len_pos + 11;
    try std.testing.expectEqual(@as(u8, 0x7f), buf[value_len_pos]);
    try std.testing.expectEqual(@as(u8, 0x81), buf[value_len_pos + 1]);
    try std.testing.expectEqual(@as(u8, 0x07), buf[value_len_pos + 2]);
    try std.testing.expectEqual(@as(u8, 'v'), buf[value_len_pos + 3]);
    try std.testing.expectEqual(@as(u8, 'v'), buf[len - 1]);

    var too_small: [1050]u8 = undefined;
    try std.testing.expectError(
        error.BufferTooSmall,
        Qpack.encodeRequest(&too_small, "GET", "example.com", "/", &.{header}, 0),
    );
}
