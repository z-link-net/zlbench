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
                try parseStatusAndHeaders(self, data[0..idx]);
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
pub fn parseStatusAndHeaders(self: *Http1Conn, headers: []const u8) !void {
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
    var val_buf: [512]u8 = undefined;
    self.server_requested_close = if (headerValue(&val_buf, headers, "connection")) |conn|
        containsIgnoreCase(conn, "close")
    else
        false;

    // 204/304/HEAD：响应无 body，头块结束即完成（204 禁止带 Content-Length）
    if (self.last_status == 204 or self.last_status == 304 or self.method_is_head) {
        self.no_body = true;
        self.body_mode = .headers;
        return;
    }

    // Transfer-Encoding: chunked 优先于 Content-Length。
    // 不能只用"值里是否出现 chunked 子串"来判定：`chunked, gzip` 里 chunked 不是
    // 最后一个编码，按 RFC 9112 §6.3 必须拒绝——否则 body 边界会被后面的编码吃掉，
    // 正是请求/响应走私最常见的错位形态。
    if (headerValue(&val_buf, headers, "transfer-encoding")) |te| {
        switch (classifyTransferEncoding(te)) {
            .chunked_final => {
                self.body_mode = .chunked;
                self.chunk_state = .size;
                return;
            },
            .chunked_not_final => return error.InvalidTransferEncoding,
            .no_chunked => {}, // 只有 identity 之类：继续走 Content-Length 判定
        }
    }
    if (headerValue(&val_buf, headers, "content-length")) |cl_val| {
        if (parseContentLength(cl_val)) |cl| {
            self.body_mode = .fixed;
            self.body_remaining = cl;
            return;
        }
    }
    // 无 CL 也非 chunked：按连接关闭分帧（HTTP/1.0 语义或 keep-alive 异常）
    self.body_mode = .until_close;
}

/// chunk size 行：`[ OWS ] 1*HEXDIG [ OWS ";" chunk-ext ] [ OWS ]`。
/// 不能按 ';' 切段取值——扩展值允许是带引号的字符串（`;foo="a;b"`），里面就含 ';'。
/// 因此只认开头的十六进制串，其后要么到行尾、要么由 ';' 引导扩展，其余一律判畸形。
pub fn chunkSizeFromLine(line: []const u8) ?usize {
    var i: usize = 0;
    while (i < line.len and std.ascii.isWhitespace(line[i])) i += 1;
    const start = i;
    while (i < line.len and std.ascii.isHex(line[i])) i += 1;
    if (i == start) return null; // 没有 hex 数字（空行/纯扩展）
    var j = i;
    while (j < line.len and std.ascii.isWhitespace(line[j])) j += 1;
    if (j < line.len and line[j] != ';') return null; // `5z` 这类尾随垃圾
    return std.fmt.parseInt(usize, line[start..i], 16) catch null; // 溢出也按畸形处理
}

/// Transfer-Encoding 取值（合并后的逗号列表）与 chunked 的分帧关系
pub const TeFraming = enum {
    no_chunked, // 未出现 chunked（identity 等）
    chunked_final, // chunked 恰好一次且位于列表末尾
    chunked_not_final, // chunked 不在末尾或重复出现：畸形，必须拒绝
};

pub fn classifyTransferEncoding(te: []const u8) TeFraming {
    var it = std.mem.splitScalar(u8, te, ',');
    var last: []const u8 = "";
    var seen: usize = 0;
    while (it.next()) |raw| {
        const v = std.mem.trim(u8, raw, " \t");
        if (v.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(v, "chunked")) seen += 1;
        last = v;
    }
    if (seen == 0) return .no_chunked;
    if (seen > 1) return .chunked_not_final;
    return if (std.ascii.eqlIgnoreCase(last, "chunked")) .chunked_final else .chunked_not_final;
}

/// Content-Length 取值：同一头域重复出现允许，但所有值必须一致
/// （合并形态 "5, 5" 是 RFC 9112 §6.1 认可的写法）。不一致就是分帧歧义，
/// 返回 null 交由 until_close 兜底，绝不能挑一个值继续解析。
pub fn parseContentLength(cl: []const u8) ?usize {
    var it = std.mem.splitScalar(u8, cl, ',');
    var acc: ?usize = null;
    while (it.next()) |raw| {
        const v = std.mem.trim(u8, raw, " \t");
        if (v.len == 0) continue;
        if (!isAsciiDecimal(v)) return null;
        const n = std.fmt.parseInt(usize, v, 10) catch return null;
        if (acc) |a| {
            if (a != n) return null;
        } else acc = n;
    }
    return acc;
}

/// 把 `piece` 追加到已累积的头域值后面；sep==0 表示首段不加分隔符。
/// 缓冲装不下返回 false（调用方据此判定"取不到值"，绝不做半截取值）。
fn appendHeaderValue(buf: []u8, len: *usize, piece: []const u8, sep: u8) bool {
    if (piece.len == 0) return true;
    const gap: usize = if (len.* > 0 and sep != 0) 1 else 0;
    if (len.* + gap + piece.len > buf.len) return false;
    if (gap == 1) {
        buf[len.*] = sep;
        len.* += 1;
    }
    @memcpy(buf[len.* .. len.* + piece.len], piece);
    len.* += piece.len;
    return true;
}

/// 取头域值：①合并同一头域的重复出现（逗号连接，RFC 9112 §3.2.2）；
/// ②展开 obs-fold 折行（把 CRLF+连续空白替换成单个 SP，RFC 9112 §5.2）。
/// 旧实现只看"第一条同名头的首个物理行"，于是
/// `Transfer-Encoding:\r\n chunked`、`Content-Length:\r\n 12` 这类合法折行
/// 会被当成缺失而退化成 until_close，压测端表现为无谓超时。
/// buf 装不下返回 null——半截的 Content-Length/Transfer-Encoding 会直接错帧。
pub fn headerValue(buf: []u8, headers: []const u8, name: []const u8) ?[]const u8 {
    // 跳过状态行
    const nl = std.mem.indexOfScalar(u8, headers, '\n') orelse return null;
    var rest = headers[nl + 1 ..];

    var len: usize = 0;
    var found = false;
    var eat_folds = false; // 上一条命中的头域是否还允许吃折行续写

    while (rest.len > 0) {
        const eol = std.mem.indexOf(u8, rest, "\r\n") orelse rest.len;
        const line = rest[0..eol];
        rest = if (eol == rest.len) rest[eol..] else rest[eol + 2 ..];

        const is_fold = line.len > 0 and (line[0] == ' ' or line[0] == '\t');
        if (is_fold) {
            if (!eat_folds) continue; // 属于别的头域，忽略
            if (!appendHeaderValue(buf, &len, std.mem.trim(u8, line, " \t"), ' ')) return null;
            continue;
        }

        if (line.len >= name.len + 1 and std.ascii.eqlIgnoreCase(line[0..name.len], name) and line[name.len] == ':') {
            const sep: u8 = if (found) ',' else 0;
            if (!appendHeaderValue(buf, &len, std.mem.trim(u8, line[name.len + 1 ..], " \t"), sep)) return null;
            found = true;
            eat_folds = true;
        } else {
            eat_folds = false; // 别的头域开始
        }
    }
    if (!found) return null;
    return buf[0..len];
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
                const chunk_size = chunkSizeFromLine(data[0..eol]) orelse return error.InvalidChunkSize;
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

test "response: H1 fixed Content-Length response parsed" {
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

test "response: H1 large fixed body streamed across reads" {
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

test "response: H1 chunked response parsed" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

test "response: H1 chunked preserves leftover next response" {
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

test "response: H1 case-insensitive Content-Length header" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 200 OK\r\nCONTENT-LENGTH: 3\r\n\r\nabc";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

test "response: H1 204 without Content-Length completes immediately" {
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

test "response: H1 304 without Content-Length completes immediately" {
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

test "response: H1 HEAD response with Content-Length has no body" {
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

test "response: H1 1xx interim response is skipped and final response parsed" {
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

test "response: H1 chunked body completes when final CRLF arrives in a later read" {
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
test "response: H1 Connection close arms server_requested_close" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expect(conn.server_requested_close);
}

test "response: H1 keep-alive response clears stale server_requested_close" {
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

test "response: H1 204 with Connection close still arms server_requested_close" {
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

test "response: H1 chunked trailers are skipped and do not corrupt next response" {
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

test "response: H1 chunked trailer line split across reads" {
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

// ============================================================================
// 评审 P3-15：解析边界样本（chunk-extension / obs-fold / TE 混淆）
// ============================================================================

test "response: chunkSizeFromLine accepts extensions/case/OWS and rejects garbage" {
    try std.testing.expectEqual(@as(?usize, 5), chunkSizeFromLine("5"));
    try std.testing.expectEqual(@as(?usize, 10), chunkSizeFromLine("A"));
    try std.testing.expectEqual(@as(?usize, 10), chunkSizeFromLine("a;ext=1"));
    // 扩展值允许是带引号字符串，里面就含 ';'：按 ';' 切段会把 size 读成 `5;foo="a`
    try std.testing.expectEqual(@as(?usize, 5), chunkSizeFromLine("5;foo=\"a;b\""));
    try std.testing.expectEqual(@as(?usize, 7), chunkSizeFromLine(" 7 "));
    try std.testing.expectEqual(@as(?usize, 0), chunkSizeFromLine("0;x"));
    try std.testing.expectEqual(@as(?usize, null), chunkSizeFromLine(""));
    try std.testing.expectEqual(@as(?usize, null), chunkSizeFromLine("  \t"));
    try std.testing.expectEqual(@as(?usize, null), chunkSizeFromLine("garbage"));
    try std.testing.expectEqual(@as(?usize, null), chunkSizeFromLine("5z"));
    try std.testing.expectEqual(@as(?usize, null), chunkSizeFromLine("5 garbage"));
    try std.testing.expectEqual(@as(?usize, null), chunkSizeFromLine(";ext=1"));
    // 超长 hex 不做静默截断：溢出即畸形（否则 chunk_remaining 会取到回绕后的小值）
    try std.testing.expectEqual(@as(?usize, null), chunkSizeFromLine("FFFFFFFFFFFFFFFFFF"));
}

test "response: classifyTransferEncoding requires chunked exactly once and last" {
    try std.testing.expectEqual(TeFraming.chunked_final, classifyTransferEncoding("chunked"));
    try std.testing.expectEqual(TeFraming.chunked_final, classifyTransferEncoding(" Chunked , "));
    try std.testing.expectEqual(TeFraming.chunked_final, classifyTransferEncoding("gzip,chunked"));
    // chunked 不在末尾 / 重复出现：都是畸形，按 RFC 9112 §6.3 必须拒绝
    try std.testing.expectEqual(TeFraming.chunked_not_final, classifyTransferEncoding("chunked,gzip"));
    try std.testing.expectEqual(TeFraming.chunked_not_final, classifyTransferEncoding("chunked,chunked"));
    try std.testing.expectEqual(TeFraming.no_chunked, classifyTransferEncoding("identity"));
    try std.testing.expectEqual(TeFraming.no_chunked, classifyTransferEncoding(""));
}

test "response: parseContentLength only accepts an unambiguous value list" {
    try std.testing.expectEqual(@as(?usize, 5), parseContentLength("5"));
    try std.testing.expectEqual(@as(?usize, 5), parseContentLength(" 5 , 5 ")); // 重复同值是合并形态
    try std.testing.expectEqual(@as(?usize, null), parseContentLength("5, 6")); // 歧义：绝不挑一个来分帧
    try std.testing.expectEqual(@as(?usize, null), parseContentLength("abc"));
    try std.testing.expectEqual(@as(?usize, null), parseContentLength(""));
}

test "response: headerValue unfolds obs-fold and merges duplicate header lines" {
    const hdr = "HTTP/1.1 200 OK\r\nTransfer-Encoding:\r\n chunked\r\nX-Other: 1\r\n\t tail\r\nContent-Length: 3\r\nContent-Length: 3\r\n\r\n";
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("chunked", headerValue(&buf, hdr, "transfer-encoding").?);
    try std.testing.expectEqualStrings("3,3", headerValue(&buf, hdr, "content-length").?);
    try std.testing.expectEqualStrings("1 tail", headerValue(&buf, hdr, "x-other").?); // 别的头域的折行不被误吃
    try std.testing.expect(headerValue(&buf, hdr, "x-nope") == null);
    // 缓冲装不下：宁可报"取不到值"，也不返回半截的 Content-Length/TE
    var tiny: [4]u8 = undefined;
    try std.testing.expect(headerValue(&tiny, hdr, "x-other") == null);
}

test "framing: folded and duplicated framing headers reach the right body mode" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();

    // 折行的 TE 同样优先于 Content-Length
    try parseStatusAndHeaders(&conn, "HTTP/1.1 200 OK\r\nTransfer-Encoding:\r\n chunked\r\nContent-Length: 99");
    try std.testing.expectEqual(BodyMode.chunked, conn.body_mode);

    conn.body_mode = .headers;
    try parseStatusAndHeaders(&conn, "HTTP/1.1 200 OK\r\nContent-Length:\r\n 12");
    try std.testing.expectEqual(BodyMode.fixed, conn.body_mode);
    try std.testing.expectEqual(@as(usize, 12), conn.body_remaining);

    // 两个不同的 Content-Length：分帧歧义，退化成 until_close 而不是"挑一个信"
    conn.body_mode = .headers;
    conn.body_remaining = 0;
    try parseStatusAndHeaders(&conn, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 6");
    try std.testing.expectEqual(BodyMode.until_close, conn.body_mode);

    // Connection 折行也要能识别（否则上一条的 close 语义会被漏掉）
    conn.body_mode = .headers;
    try parseStatusAndHeaders(&conn, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection:\r\n keep-alive\r\n\t , close");
    try std.testing.expect(conn.server_requested_close);
}

test "response: H1 chunk with quoted extension parses end to end" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5;foo=\"a;b\"\r\nhello\r\nA;bar\r\nworld 1234\r\n0\r\n\r\n";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expect(try checkResponseComplete(&conn, &m));
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

test "response: H1 smuggling-shaped Transfer-Encoding fails closed instead of mis-framing" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    const resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked, gzip\r\nContent-Length: 5\r\n\r\nhello";
    @memcpy(conn.recv_buf[0..resp.len], resp);
    conn.recv_len = resp.len;
    try std.testing.expectError(error.InvalidTransferEncoding, checkResponseComplete(&conn, &m));
}
