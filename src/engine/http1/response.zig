//! HTTP/1 响应解析：状态行/头部字段提取、Content-Length 与 chunked body 状态机。
//!
//! 从 engine/http1.zig 拆出。该组方法不引用任何留守私有成员（实测代价为 0），只读写
//! Http1Conn 的解析字段，因此是天然切点；BodyMode/ChunkState 属解析器状态，一并迁入。
const std = @import("std");
const http1 = @import("../http1.zig");
const Http1Conn = http1.Http1Conn;
const metrics = http1.metrics;

/// HTTP/1.1 响应 body 分帧模式
pub const BodyMode = enum {
    headers, // 仍在解析响应头
    fixed, // Content-Length 分帧
    chunked, // Transfer-Encoding: chunked
    until_close, // 无显式分帧，至连接关闭
};

pub const ChunkState = enum { size, data, crlf, trailer };

/// 流式消费 recv_buf 前部，按当前 body 分帧模式推进。完成后 recv_buf 起始即为下一响应。
pub fn checkResponseComplete(self: *Http1Conn, m: *metrics.WorkerMetrics) !bool {
    _ = m;
    while (true) {
        switch (self.body_mode) {
            .headers => {
                const data = self.recv_buf[0..self.recv_len];
                const idx = std.mem.indexOf(u8, data, "\r\n\r\n") orelse return false;
                // 解析状态码与分帧相关头部
                parseStatusAndHeaders(self, data[0..idx]);
                // 丢弃已处理的 header（含末尾 \r\n\r\n），buffer 起始变为 body
                const header_total = idx + 4;
                const leftover = self.recv_len - header_total;
                if (leftover > 0) {
                    std.mem.copyForwards(u8, self.recv_buf[0..leftover], self.recv_buf[header_total..self.recv_len]);
                }
                self.recv_len = leftover;
                // 1xx 中间响应：丢弃该头块，继续解析后续响应
                if (self.interim_1xx) continue;
                // 204/304/HEAD：无 body，立即完成
                if (self.no_body) {
                    self.body_mode = .headers;
                    return true;
                }
                // 无 body（Content-Length: 0）即完成
                if (self.body_mode == .fixed and self.body_remaining == 0) {
                    self.body_mode = .headers;
                    return true;
                }
                // 否则进入 body 消费循环
                continue;
            },
            .fixed => {
                // body 不需保留内容，仅按字节计数推进
                if (self.recv_len >= self.body_remaining) {
                    const excess = self.recv_len - self.body_remaining;
                    if (excess > 0) {
                        std.mem.copyForwards(u8, self.recv_buf[0..excess], self.recv_buf[self.body_remaining..self.recv_len]);
                    }
                    self.recv_len = excess;
                    self.body_mode = .headers;
                    return true;
                }
                // 当前缓冲全部属于 body，消耗之
                self.body_remaining -= self.recv_len;
                self.recv_len = 0;
                return false;
            },
            .chunked => {
                if (try parseChunk(self)) {
                    self.body_mode = .headers;
                    return true;
                }
                return false;
            },
            .until_close => {
                // 无显式分帧，响应仅在连接关闭时完成（由 driveRead 的 r==0 路径处理重连）
                return false;
            },
        }
    }
}

/// 从响应头解析状态码，并据此设定 body 分帧模式
pub fn parseStatusAndHeaders(self: *Http1Conn, headers: []const u8) void {
    self.interim_1xx = false;
    self.no_body = false;
    if (headers.len >= 12 and std.mem.startsWith(u8, headers, "HTTP/1.") and headers[8] == ' ' and isAsciiDecimal(headers[9..12])) {
        self.last_status = std.fmt.parseInt(u16, headers[9..12], 10) catch 0;
        if (self.last_status < 100 or self.last_status > 599) self.last_status = 0;
    } else {
        self.last_status = 0;
    }

    // 1xx 中间响应：无 body，跳过该响应继续解析（RFC 7230 §3.3）
    if (self.last_status >= 100 and self.last_status < 200) {
        self.interim_1xx = true;
        self.body_mode = .headers;
        return;
    }
    // Connection 头决定本条最终响应后服务端是否收链。必须放在各 early-return 之前，
    // 否则 chunked / Content-Length / 204 等常见分支会提前返回，永远读不到这个判定。
    // 缺失即 keep-alive（HTTP/1.1 默认），所以显式复位，不让上一条的宣告残留到本条。
    self.server_requested_close = if (findHeaderValue(headers, "connection")) |conn|
        containsIgnoreCase(conn, "close")
    else
        false;

    // 204/304/HEAD：响应无 body，头块结束即完成（204 禁止带 Content-Length）
    if (self.last_status == 204 or self.last_status == 304 or self.method_is_head) {
        self.no_body = true;
        self.body_mode = .headers;
        return;
    }

    // Transfer-Encoding: chunked 优先于 Content-Length
    if (findHeaderValue(headers, "transfer-encoding")) |te| {
        if (containsIgnoreCase(te, "chunked")) {
            self.body_mode = .chunked;
            self.chunk_state = .size;
            return;
        }
    }
    if (findHeaderValue(headers, "content-length")) |cl_val| {
        if (isAsciiDecimal(cl_val)) if (std.fmt.parseInt(usize, cl_val, 10)) |cl| {
            self.body_mode = .fixed;
            self.body_remaining = cl;
            return;
        } else |_| {};
    }
    // 无 CL 也非 chunked：按连接关闭分帧（HTTP/1.0 语义或 keep-alive 异常）
    self.body_mode = .until_close;
}

/// 在头部区按行查找指定头域值（大小写不敏感），返回去除空白后的值切片
pub fn findHeaderValue(headers: []const u8, name: []const u8) ?[]const u8 {
    // 跳过状态行
    var rest = headers;
    if (std.mem.indexOf(u8, rest, "\r\n")) |eol| {
        rest = rest[eol + 2 ..];
    } else return null;

    while (rest.len > 0) {
        const line_end = std.mem.indexOf(u8, rest, "\r\n") orelse rest.len;
        const line = rest[0..line_end];
        if (line.len > name.len + 1 and
            std.ascii.eqlIgnoreCase(line[0..name.len], name) and
            line[name.len] == ':')
        {
            return std.mem.trim(u8, line[name.len + 1 ..], " \t");
        }
        if (line_end == rest.len) break;
        rest = rest[line_end + 2 ..];
    }
    return null;
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn isAsciiDecimal(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// chunked 传输编码流式解析：消费 recv_buf 前部 chunk，完成后返回 true
pub fn parseChunk(self: *Http1Conn) !bool {
    while (true) {
        switch (self.chunk_state) {
            .size => {
                const data = self.recv_buf[0..self.recv_len];
                const eol = std.mem.indexOf(u8, data, "\r\n") orelse return false;
                // chunk size 行可能含扩展 (;ext)，仅取 hex 前缀
                const semicolon = std.mem.indexOfScalar(u8, data[0..eol], ';') orelse eol;
                const size_str = std.mem.trim(u8, data[0..semicolon], " \t");
                const chunk_size = std.fmt.parseInt(usize, size_str, 16) catch return error.InvalidChunkSize;
                const line_total = eol + 2;
                const leftover = self.recv_len - line_total;
                if (leftover > 0) {
                    std.mem.copyForwards(u8, self.recv_buf[0..leftover], self.recv_buf[line_total..self.recv_len]);
                }
                self.recv_len = leftover;

                if (chunk_size == 0) {
                    // 末尾 chunk：进入 trailer 区扫描，直到空行（无 trailer 时首行即空行）
                    self.chunk_state = .trailer;
                }
                self.chunk_remaining = chunk_size;
                if (chunk_size > 0) self.chunk_state = .data;
            },
            .data => {
                if (self.recv_len == 0) return false;
                const take = @min(self.recv_len, self.chunk_remaining);
                if (take > 0) {
                    const l = self.recv_len - take;
                    if (l > 0) {
                        std.mem.copyForwards(u8, self.recv_buf[0..l], self.recv_buf[take..self.recv_len]);
                    }
                    self.recv_len = l;
                }
                self.chunk_remaining -= take;
                if (self.chunk_remaining == 0) {
                    self.chunk_state = .crlf;
                }
            },
            .crlf => {
                if (self.recv_len < 2) return false;
                if (self.recv_buf[0] != '\r' or self.recv_buf[1] != '\n') {
                    return error.InvalidChunkCrlf;
                }
                const l = self.recv_len - 2;
                if (l > 0) {
                    std.mem.copyForwards(u8, self.recv_buf[0..l], self.recv_buf[2..self.recv_len]);
                }
                self.recv_len = l;
                self.chunk_state = .size;
            },
            .trailer => {
                // 跳过 trailer 区直到空行；空行（"\r\n"）即 chunked body 结束
                // 处理"0\r\n"与空行分片到达以及下一条响应已在缓冲中的情况
                var pos: usize = 0;
                while (true) {
                    if (pos + 2 > self.recv_len) return false; // 等待更多数据（含 CRLF 分片）
                    const eol = std.mem.indexOfPos(u8, self.recv_buf[0..self.recv_len], pos, "\r\n") orelse return false;
                    if (eol == pos) {
                        // 空行：body 结束，其后的字节属于下一响应
                        const consume = eol + 2;
                        const l2 = self.recv_len - consume;
                        if (l2 > 0) {
                            std.mem.copyForwards(u8, self.recv_buf[0..l2], self.recv_buf[consume..self.recv_len]);
                        }
                        self.recv_len = l2;
                        self.chunk_state = .size;
                        return true;
                    }
                    pos = eol + 2; // 跳过一条 trailer 行
                }
            },
        }
    }
}

test "H1 fixed Content-Length response parsed" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(u16, 200), conn.last_status);
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

test "H1 large fixed body streamed across reads" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const hdr = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n";
    @memcpy(conn.recv_buf[0..hdr.len], hdr);
    conn.recv_len = hdr.len;
    @memcpy(conn.recv_buf[hdr.len .. hdr.len + 3], "abc");
    conn.recv_len = hdr.len + 3;
    try std.testing.expect(!(try checkResponseComplete(&conn, &m)));
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
    @memcpy(conn.recv_buf[0..7], "defghij");
    conn.recv_len = 7;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

test "H1 chunked response parsed" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

test "H1 chunked preserves leftover next response" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\nHTTP/1.1 204";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(usize, 12), conn.recv_len);
    try std.testing.expectEqualStrings("HTTP/1.1 204", conn.recv_buf[0..conn.recv_len]);
}

test "H1 case-insensitive Content-Length header" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 200 OK\r\nCONTENT-LENGTH: 3\r\n\r\nabc";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

test "H1 204 without Content-Length completes immediately" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 204 No Content\r\n\r\n";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(u16, 204), conn.last_status);
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

test "H1 304 without Content-Length completes immediately" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 304 Not Modified\r\n\r\n";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(u16, 304), conn.last_status);
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

test "H1 HEAD response with Content-Length has no body" {
    var conn = try Http1Conn.init(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1, "HEAD", &.{}, null);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(u16, 200), conn.last_status);
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

test "H1 1xx interim response is skipped and final response parsed" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(u16, 200), conn.last_status);
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

test "H1 chunked body completes when final CRLF arrives in a later read" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const part1 = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n";
    @memcpy(conn.recv_buf[0..part1.len], part1);
    conn.recv_len = part1.len;
    try std.testing.expect(!(try checkResponseComplete(&conn, &m)));
    @memcpy(conn.recv_buf[0..2], "\r\n");
    conn.recv_len = 2;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

// 服务端收链宣告必须被识别：否则闭环会把下一个请求写进必关的连接，该请求 100% 变成
// requests_failed（而读侧 EOF 分支不记 errors_read_write，现象上就是无来由的尾数失败）。
test "H1 Connection close arms server_requested_close" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expect(conn.server_requested_close);
}

test "H1 keep-alive response clears stale server_requested_close" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const closing = "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: close\r\n\r\nx";
    @memcpy(conn.recv_buf[0..closing.len], closing);
    conn.recv_len = closing.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expect(conn.server_requested_close);

    // 重连后的下一条响应不带 Connection 头：显式复位，不能把上一条的宣告当成本轮结论
    const alive = "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nx";
    @memcpy(conn.recv_buf[0..alive.len], alive);
    conn.recv_len = alive.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expect(!conn.server_requested_close);
}

test "H1 204 with Connection close still arms server_requested_close" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(u16, 204), conn.last_status);
    try std.testing.expect(conn.server_requested_close);
}

test "H1 chunked trailers are skipped and do not corrupt next response" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX-Trailer: 1\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(u16, 200), conn.last_status);
    // 保留余下完整响应供下一轮解析
    try std.testing.expect(conn.recv_len > 0);
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

test "H1 chunked trailer line split across reads" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const part1 = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX-Trailer: 1\r\n";
    @memcpy(conn.recv_buf[0..part1.len], part1);
    conn.recv_len = part1.len;
    try std.testing.expect(!(try checkResponseComplete(&conn, &m)));
    @memcpy(conn.recv_buf[0..2], "\r\n");
    conn.recv_len = 2;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}
