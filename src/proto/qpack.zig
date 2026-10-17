const std = @import("std");
pub const zlquic = @import("zlquic");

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
    pub fn parseStatus(data: []const u8) u16 {
        for (data) |b| {
            switch (b) {
                0xd8 => return 103, // 0xc0 | 24 (:status 103)
                0xd9 => return 200, // 0xc0 | 25 (:status 200)
                0xda => return 304, // 0xc0 | 26 (:status 304)
                0xdb => return 404, // 0xc0 | 27 (:status 404)
                0xdc => return 503, // 0xc0 | 28 (:status 503)
                else => {},
            }
        }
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
        return 200; // 缺省 200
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

    try std.testing.expectEqual(@as(u16, 200), Qpack.parseStatus(&[_]u8{0xd9}));
    try std.testing.expectEqual(@as(u16, 503), Qpack.parseStatus(&[_]u8{0xdc}));
    try std.testing.expectEqual(@as(u16, 502), Qpack.parseStatus("status: 502 Bad Gateway"));
}
