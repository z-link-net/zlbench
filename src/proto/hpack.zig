const std = @import("std");

/// HTTP/2 HPACK 极速静态编码器与解析器 (RFC 7541)
/// 针对压测热路径进行常量级优化，零堆内存分配。
pub const Hpack = struct {
    /// 为 GET 请求快速生成紧凑的 HPACK 编码头块
    /// 包含:
    ///   :method GET (静态索引 2 -> 0x82)
    ///   :scheme https (静态索引 7 -> 0x87)
    ///   :path / (静态索引 4 -> 0x84)
    ///   :authority <host> (静态名称索引 1, 无索引字面量)
    /// 为 GET 请求快速生成紧凑的 HPACK 编码头块
    /// 包含:
    ///   :method GET (静态索引 2 -> 0x82)
    ///   :scheme https (静态索引 7 -> 0x87) 或 http (静态索引 6 -> 0x86)
    ///   :path / (静态索引 4 -> 0x84)
    ///   :authority <host> (静态名称索引 1, 无索引字面量)
    pub fn encodeGetRequest(buf: []u8, host: []const u8, path: []const u8, is_tls: bool) !usize {
        var idx: usize = 0;

        // 1. :method GET -> 0x82
        if (idx >= buf.len) return error.BufferTooSmall;
        buf[idx] = 0x82;
        idx += 1;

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
            if (idx + 1 + path.len >= buf.len) return error.BufferTooSmall;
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

        return idx;
    }

    /// 从响应头数据中快速探测 HTTP 状态码
    pub fn parseStatus(data: []const u8) u16 {
        for (data) |b| {
            switch (b) {
                0x88 => return 200, // 静态索引 8 -> :status 200
                0x89 => return 204, // 静态索引 9 -> :status 204
                0x8a => return 206, // 静态索引 10 -> :status 206
                0x8b => return 304, // 静态索引 11 -> :status 304
                0x8c => return 400, // 静态索引 12 -> :status 400
                0x8d => return 404, // 静态索引 13 -> :status 404
                0x8e => return 500, // 静态索引 14 -> :status 500
                else => {},
            }
        }
        // 如果未命中已知索引，扫描 ASCII 状态码模式 (如 "502", "503", "403")
        if (data.len >= 3) {
            var i: usize = 0;
            while (i + 3 <= data.len) : (i += 1) {
                const b0 = data[i];
                const b1 = data[i + 1];
                const b2 = data[i + 2];
                if (b0 >= '1' and b0 <= '5' and b1 >= '0' and b1 <= '9' and b2 >= '0' and b2 <= '9') {
                    return (@as(u16, b0 - '0') * 100) + (@as(u16, b1 - '0') * 10) + @as(u16, b2 - '0');
                }
            }
        }
        return 200; // 默认推断为成功
    }
};

test "Hpack GET encoding" {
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
