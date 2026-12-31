//! 完整 HTTP 请求/响应读取（2026-10-26 评审 P1-5）。
//! 旧实现 webui/agent/编排侧都是"单次 recv 当收齐"：TCP 把 header 与 body 分片
//! 送达（高负载、大 body 下的常态）时随机解析失败；>8KB 的 job 提交体直接不可用。
//! 本模块循环读到 header 完整（\\r\\n\\r\\n），再按 Content-Length 补齐 body。
const std = @import("std");

const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("unistd.h");
});

pub const Error = error{ Closed, TooLarge, InvalidContentLength };

pub fn header(req: []const u8, name: []const u8) ?[]const u8 {
    const header_end = std.mem.indexOf(u8, req, "\r\n\r\n") orelse req.len;
    var it = std.mem.splitScalar(u8, req[0..header_end], '\n');
    _ = it.next(); // 跳过 request line
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, "\r");
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " ");
        const val = std.mem.trim(u8, line[colon + 1 ..], " ");
        if (std.ascii.eqlIgnoreCase(key, name)) return val;
    }
    return null;
}

fn contentLength(headers: []const u8) Error!?usize {
    var found: ?usize = null;
    var it = std.mem.splitScalar(u8, headers, '\n');
    _ = it.next();
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \r\t");
        const colon = std.mem.indexOfScalar(u8, t, ':') orelse continue;
        const name = std.mem.trim(u8, t[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "content-length")) continue;
        const v = std.mem.trim(u8, t[colon + 1 ..], " \t");
        const parsed = std.fmt.parseInt(usize, v, 10) catch return error.InvalidContentLength;
        if (found) |prev| {
            if (prev != parsed) return error.InvalidContentLength;
        } else {
            found = parsed;
        }
    }
    return found;
}

/// 循环 recv 直到 buf 中出现 end-of-headers；返回 end-of-headers 偏移（含其后的 \r\n\r\n）。
fn recvUntilHeaders(fd: std.posix.fd_t, buf: []u8, n: *usize) Error!usize {
    while (true) {
        if (std.mem.indexOf(u8, buf[0..n.*], "\r\n\r\n")) |he| return he + 4;
        if (n.* >= buf.len) return Error.TooLarge;
        const r = c.recv(fd, @ptrCast(&buf[n.*]), buf.len - n.*, 0);
        if (r <= 0) return Error.Closed; // 含 SO_RCVTIMEO 到期（EAGAIN）
        n.* += @intCast(r);
    }
}

/// 读取完整 HTTP 请求。返回 buf 前缀（header + 按 Content-Length 收齐的 body）。
/// 无 Content-Length 视为纯 header 请求（GET）。超限 → TooLarge（调用方回 413）。
pub fn readRequest(fd: std.posix.fd_t, buf: []u8) Error![]u8 {
    var n: usize = 0;
    const header_end = try recvUntilHeaders(fd, buf, &n);
    if (try contentLength(buf[0 .. header_end - 4])) |cl| {
        if (cl > buf.len - header_end) return Error.TooLarge;
        while (n < header_end + cl) {
            const r = c.recv(fd, @ptrCast(&buf[n]), buf.len - n, 0);
            if (r <= 0) return Error.Closed;
            n += @intCast(r);
        }
    }
    return buf[0..n];
}

/// 读取完整 HTTP 响应：有 Content-Length 按长度收齐；没有则读到对端 FIN（close 语义）。
pub fn readResponse(fd: std.posix.fd_t, buf: []u8) Error![]u8 {
    var n: usize = 0;
    const header_end = try recvUntilHeaders(fd, buf, &n);
    if (try contentLength(buf[0 .. header_end - 4])) |cl| {
        if (cl > buf.len - header_end) return Error.TooLarge;
        while (n < header_end + cl) {
            const r = c.recv(fd, @ptrCast(&buf[n]), buf.len - n, 0);
            if (r <= 0) return Error.Closed;
            n += @intCast(r);
        }
        return buf[0..n];
    }
    // 无 CL：读到 EOF
    while (true) {
        if (n >= buf.len) return Error.TooLarge;
        const r = c.recv(fd, @ptrCast(&buf[n]), buf.len - n, 0);
        if (r == 0) return buf[0..n];
        if (r < 0) return Error.Closed;
        n += @intCast(r);
    }
}

fn writeAll(fd: std.posix.fd_t, bytes: []const u8) void {
    var left = bytes;
    while (left.len > 0) {
        const w = c.send(fd, @ptrCast(left.ptr), left.len, 0);
        if (w <= 0) return;
        left = left[@intCast(w)..];
    }
}

/// 半关闭：只发 FIN 不丢弃缓冲。socketpair 为共享缓冲语义——对写端 close/RDWR shutdown
/// 会在读端尚未取走数据时触发 RST 丢数据（实测），优雅 EOF 只能用 shutdown(SHUT_WR)。
fn writeEof(fd: std.posix.fd_t, bytes: []const u8) void {
    writeAll(fd, bytes);
    _ = std.c.shutdown(fd, std.posix.SHUT.WR);
}

test "http_request: readRequest reassembles fragmented headers and body" {
    const sp = blk: {
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
        break :blk fds;
    };
    defer {
        _ = std.c.close(sp[0]);
        _ = std.c.close(sp[1]);
    }
    // 故意三段写：半个 header、header 尾 + 半个 body、body 尾——内核缓冲后一次读
    writeAll(sp[1], "POST /api/v1/jobs HTTP/1.1\r\nContent-Len");
    writeAll(sp[1], "gth: 11\r\n\r\n{\"a\":1,");
    writeAll(sp[1], "\"b\":2}");
    var buf: [4096]u8 = undefined;
    const req = try readRequest(sp[0], &buf);
    try std.testing.expectEqualStrings(
        "POST /api/v1/jobs HTTP/1.1\r\nContent-Length: 11\r\n\r\n{\"a\":1,\"b\":2}",
        req,
    );
}

test "http_request: readRequest handles bodyless GET and rejects oversized" {
    const sp = blk: {
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
        break :blk fds;
    };
    defer {
        _ = std.c.close(sp[0]);
        _ = std.c.close(sp[1]);
    }
    writeAll(sp[1], "GET /api/status HTTP/1.1\r\nHost: x\r\n\r\n");
    var buf: [4096]u8 = undefined;
    const req = try readRequest(sp[0], &buf);
    try std.testing.expect(std.mem.endsWith(u8, req, "\r\n\r\n"));

    // Content-Length 超过剩余缓冲 → TooLarge（fail-closed，不是截断后硬解析）
    const sp2 = blk: {
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
        break :blk fds;
    };
    defer {
        _ = std.c.close(sp2[0]);
        _ = std.c.close(sp2[1]);
    }
    writeAll(sp2[1], "POST /x HTTP/1.1\r\nContent-Length: 100000\r\n\r\n");
    var small: [128]u8 = undefined;
    try std.testing.expectError(Error.TooLarge, readRequest(sp2[0], &small));
}

test "http_request: readRequest detects peer close mid-header" {
    const sp = blk: {
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
        break :blk fds;
    };
    writeEof(sp[1], "GET /pi"); // FIN 语义对：recv 读到 0 → Closed（裸 close 会 RST 吞数据）
    var buf: [128]u8 = undefined;
    try std.testing.expectError(Error.Closed, readRequest(sp[0], &buf));
    _ = std.c.close(sp[0]);
    _ = std.c.close(sp[1]);
}

test "http_request: readResponse honors Content-Length and EOF mode" {
    const sp = blk: {
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
        break :blk fds;
    };
    defer _ = std.c.close(sp[1]); // 读完后才关写端：先关闭会触发 RST 丢弃共享缓冲
    writeEof(sp[1], "HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\n{\"ok\":true}");
    var buf: [4096]u8 = undefined;
    const resp = try readResponse(sp[0], &buf);
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\n{\"ok\":true}", resp);

    // 同一对 socket 续接 EOF 模式响应：残段清理后 recv=0 → 以已读前缀返回
    const sp2 = blk: {
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds) != 0) return error.Unexpected;
        break :blk fds;
    };
    defer _ = std.c.close(sp2[1]);
    writeEof(sp2[1], "HTTP/1.1 200 OK\r\n\r\nbody-to-eof");
    var buf2: [4096]u8 = undefined;
    const resp2 = try readResponse(sp2[0], &buf2);
    try std.testing.expect(std.mem.endsWith(u8, resp2, "body-to-eof"));
    _ = std.c.close(sp2[0]);
}

test "http_request: contentLength is case-insensitive, strict and duplicate-aware" {
    try std.testing.expectEqual(@as(?usize, 42), try contentLength("GET /x HTTP/1.1\r\nContent-Length: 42\r\n"));
    try std.testing.expectEqual(@as(?usize, 7), try contentLength("GET /x HTTP/1.1\r\ncoNTENT-leNGTH:7\r\n"));
    try std.testing.expectEqual(@as(?usize, null), try contentLength("GET /x HTTP/1.1\r\nConnection: close\r\n"));
    try std.testing.expectError(Error.InvalidContentLength, contentLength("GET /x HTTP/1.1\r\nContent-Length: notanumber\r\n"));
    try std.testing.expectError(Error.InvalidContentLength, contentLength("GET /x HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 6\r\n"));
    try std.testing.expectEqual(@as(?usize, 5), try contentLength("GET /x HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 5\r\n"));
}
