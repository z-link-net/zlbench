//! P7 D7.1: zlstack mgmt UDS 采样客户端（`show app-runtime-json`）。
//!
//! 连接到 zlstack mgmt Unix socket，发送单个命令并读取完整 JSON 响应；
//! 解析由 `server_sample.parse` 负责。

const std = @import("std");

const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("sys/un.h");
    @cInclude("unistd.h");
    @cInclude("poll.h");
    @cInclude("errno.h");
});

pub const FetchError = error{
    PathTooLong,
    SocketFailed,
    ConnectFailed,
    WriteFailed,
    PollFailed,
    Timeout,
    ReadFailed,
    OutOfMemory,
};

fn errnoIs(err: c_int, expected: c_int) bool {
    return err == expected;
}

/// 发送 `show app-runtime-json\n` 并返回 mgmt JSON 文本（调用方 free）。
pub fn fetchAppRuntimeJson(allocator: std.mem.Allocator, socket_path: []const u8, timeout_ms: i32) FetchError![]u8 {
    var addr: c.sockaddr_un = std.mem.zeroes(c.sockaddr_un);
    const path_cap = @sizeOf(@TypeOf(addr.sun_path));
    if (socket_path.len == 0 or socket_path.len >= path_cap) return error.PathTooLong;
    addr.sun_family = c.AF_UNIX;
    @memcpy(addr.sun_path[0..socket_path.len], socket_path);
    addr.sun_path[socket_path.len] = 0;

    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    defer _ = c.close(fd);

    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr_un)) != 0) return error.ConnectFailed;
    const cmd = "show app-runtime-json\n";
    if (c.write(fd, cmd.ptr, cmd.len) != cmd.len) return error.WriteFailed;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var pfd = [_]c.pollfd{.{ .fd = fd, .events = c.POLLIN, .revents = 0 }};
    while (true) {
        const pr = c.poll(&pfd, 1, timeout_ms);
        if (pr < 0) {
            const e = std.c._errno().*;
            if (errnoIs(e, c.EINTR)) continue;
            return error.PollFailed;
        }
        if (pr == 0) return error.Timeout;
        var buf: [4096]u8 = undefined;
        const n = c.read(fd, &buf, buf.len);
        if (n < 0) {
            const e = std.c._errno().*;
            if (errnoIs(e, c.EINTR)) continue;
            return error.ReadFailed;
        }
        if (n == 0) break;
        out.appendSlice(allocator, buf[0..@intCast(n)]) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

fn runTestServer(path: []const u8, payload: []const u8, ready: *std.atomic.Value(bool), failed: *std.atomic.Value(bool)) void {
    var addr: c.sockaddr_un = std.mem.zeroes(c.sockaddr_un);
    if (path.len >= @sizeOf(@TypeOf(addr.sun_path))) {
        failed.store(true, .release);
        return;
    }
    addr.sun_family = c.AF_UNIX;
    @memcpy(addr.sun_path[0..path.len], path);
    addr.sun_path[path.len] = 0;
    const sfd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (sfd < 0) {
        failed.store(true, .release);
        return;
    }
    defer _ = c.close(sfd);
    _ = c.unlink(addr.sun_path[0..path.len :0].ptr);
    if (c.bind(sfd, @ptrCast(&addr), @sizeOf(c.sockaddr_un)) != 0 or c.listen(sfd, 1) != 0) {
        failed.store(true, .release);
        return;
    }
    ready.store(true, .release);
    const cfd = c.accept(sfd, null, null);
    if (cfd < 0) {
        failed.store(true, .release);
        return;
    }
    defer _ = c.close(cfd);
    var buf: [128]u8 = undefined;
    const n = c.read(cfd, &buf, buf.len);
    if (n <= 0 or std.mem.indexOf(u8, buf[0..@intCast(n)], "show app-runtime-json") == null) {
        failed.store(true, .release);
        return;
    }
    var off: usize = 0;
    while (off < payload.len) {
        const w = c.write(cfd, payload[off..].ptr, payload.len - off);
        if (w <= 0) {
            failed.store(true, .release);
            return;
        }
        off += @intCast(w);
    }
}

test "server_sample_client: fetches app-runtime-json over UDS" {
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/zlbench-mgmt-{d}.sock", .{@import("time.zig").nanoTimestamp()});
    const payload = "{\"app_runtime_count\":0,\"copied_count\":0,\"truncated\":false,\"app_runtimes\":[]}\n";
    var ready = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    var server = try std.Thread.spawn(.{}, runTestServer, .{ path, payload, &ready, &failed });
    var joined = false;
    defer if (!joined) server.join();
    while (!ready.load(.acquire) and !failed.load(.acquire)) std.Thread.yield() catch std.atomic.spinLoopHint();
    if (failed.load(.acquire)) return error.TestUnexpectedResult;
    const response = try fetchAppRuntimeJson(std.testing.allocator, path, 2_000);
    defer std.testing.allocator.free(response);
    server.join();
    joined = true;
    _ = c.unlink(path.ptr);
    try std.testing.expect(!failed.load(.acquire));
    try std.testing.expectEqualStrings(payload, response);
}

test "server_sample_client: rejects overlong path" {
    var long_path = [_]u8{'a'} ** 200;
    try std.testing.expectError(error.PathTooLong, fetchAppRuntimeJson(std.testing.allocator, long_path[0..], 100));
}
