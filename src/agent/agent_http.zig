//! Agent HTTP 响应与请求路径解析工具。
//!
//! 从 agent.zig 拆出（按 RPC 传输职责重构）。只处理 HTTP 头/路径与响应写出，
//! 不持有任务槽状态。

const std = @import("std");
const address = @import("../proto/address.zig");

const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("unistd.h");
    @cInclude("errno.h");
});

pub fn parseSampleCursor(path: []const u8) !?u64 {
    const query = std.mem.indexOfScalar(u8, path, '?') orelse return null;
    var items = std.mem.splitScalar(u8, path[query + 1 ..], '&');
    const key = "sample_cursor=";
    var result: ?u64 = null;
    while (items.next()) |item| {
        if (!std.mem.startsWith(u8, item, key)) continue;
        if (result != null) return error.DuplicateCursor;
        result = try std.fmt.parseInt(u64, item[key.len..], 10);
    }
    return result;
}

/// An absent ID preserves the legacy default. A malformed ID must never select it.
pub fn parseTaskIdParam(path: []const u8) error{InvalidTaskId}!?u64 {
    const q = std.mem.indexOfScalar(u8, path, '?') orelse return null;
    var it = std.mem.splitScalar(u8, path[q + 1 ..], '&');
    const key = "task=";
    var result: ?u64 = null;
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv, "task")) return error.InvalidTaskId;
        if (!std.mem.startsWith(u8, kv, key)) continue;
        if (result != null) return error.InvalidTaskId;
        const id = std.fmt.parseInt(u64, kv[key.len..], 10) catch return error.InvalidTaskId;
        if (id == 0) return error.InvalidTaskId;
        result = id;
    }
    return result;
}

pub fn readPhaseTag(line: []const u8) ?[]const u8 {
    inline for (.{ "scheduled", "warming_up", "measuring", "draining", "stopping" }) |phase| {
        if (std.mem.eql(u8, line, std.fmt.comptimePrint("{{\"phase\":\"{s}\"}}", .{phase}))) return std.fmt.comptimePrint("\"{s}\"", .{phase});
    }
    return null;
}

pub fn handleSourceProbe(fd: c_int, req: []const u8) !void {
    const header_end = std.mem.indexOf(u8, req, "\r\n\r\n") orelse return error.InvalidRequest;
    const ip = req[header_end + 4 ..];
    const invalid = "{\"status\":\"error\",\"message\":\"expected an IPv4 or IPv6 literal\"}";
    if (std.mem.indexOfScalar(u8, ip, 0) != null) return sendAgentJson(fd, 400, invalid);
    const source = address.parseBindLiteral(ip) orelse return sendAgentJson(fd, 400, invalid);

    const sock = c.socket(source.family(), c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (sock < 0) return sendAgentJson(fd, 500, "{\"status\":\"error\",\"message\":\"probe socket unavailable\"}");
    defer _ = c.close(sock);
    const bound = c.bind(sock, @ptrCast(&source.sa), source.len) == 0;
    return sendAgentJson(fd, 200, if (bound) "{\"source_present\":true}" else "{\"source_present\":false}");
}

pub fn sendAgentJson(fd: c_int, code: u16, json: []const u8) !void {
    var hdr_buf: [256]u8 = undefined;
    const status_text = switch (code) {
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        429 => "Too Many Requests",
        else => "Internal Server Error",
    };
    const hdr = try std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ code, status_text, json.len });
    try sendAll(fd, hdr);
    try sendAll(fd, json);
}

pub fn sendAll(fd: c_int, bytes: []const u8) !void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const n = c.send(fd, bytes[sent..].ptr, bytes.len - sent, c.MSG_NOSIGNAL);
        if (n < 0 and std.c._errno().* == c.EINTR) continue;
        if (n <= 0) return error.ResponseSendFailed;
        sent += @intCast(n);
    }
}
