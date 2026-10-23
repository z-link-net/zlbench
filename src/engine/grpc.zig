const std = @import("std");
const proto_buf = @import("../proto/protobuf.zig");
const metrics_mod = @import("../stats/metrics.zig");
const time = @import("../stats/time.zig");
const cli = @import("../cli.zig");

pub const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("netinet/tcp.h");
    @cInclude("arpa/inet.h");
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("sys/epoll.h");
    @cInclude("errno.h");
});

pub const GrpcStatus = enum(u32) {
    ok = 0,
    cancelled = 1,
    unknown = 2,
    invalid_argument = 3,
    deadline_exceeded = 4,
    not_found = 5,
    already_exists = 6,
    permission_denied = 7,
    resource_exhausted = 8,
    failed_precondition = 9,
    aborted = 10,
    out_of_range = 11,
    unimplemented = 12,
    internal = 13,
    unavailable = 14,
    data_loss = 15,
    unauthenticated = 16,
};

/// 运行纯 Zig 原生 gRPC / Protobuf 性能压测引擎
pub fn runGrpcEngine(
    allocator: std.mem.Allocator,
    cfg: cli.Config,
    metrics: *metrics_mod.WorkerMetrics,
    stop_flag: *const bool,
) !void {
    const conns_count = if (cfg.connections > 0) cfg.connections else 10;
    const epoll_fd = c.epoll_create1(0);
    if (epoll_fd < 0) return error.EpollCreateFailed;
    defer _ = c.close(epoll_fd);

    const sock_fds = try allocator.alloc(c_int, conns_count);
    defer allocator.free(sock_fds);

    for (sock_fds, 0..) |*fd, idx| {
        fd.* = c.socket(if (cfg.url.is_ipv6) c.AF_INET6 else c.AF_INET, c.SOCK_STREAM | c.SOCK_NONBLOCK, 0);
        if (fd.* < 0) return error.SocketCreationFailed;

        const one: c_int = 1;
        _ = c.setsockopt(fd.*, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));

        var target_addr: c.sockaddr_in = std.mem.zeroes(c.sockaddr_in);
        target_addr.sin_family = c.AF_INET;
        target_addr.sin_port = std.mem.nativeToBig(u16, cfg.url.port);
        var ip_buf: [64]u8 = undefined;
        const tip = if (cfg.target_ip.len > 0) cfg.target_ip else cfg.url.host;
        @memcpy(ip_buf[0..tip.len], tip);
        ip_buf[tip.len] = 0;
        _ = c.inet_pton(c.AF_INET, &ip_buf, &target_addr.sin_addr);

        _ = c.connect(fd.*, @ptrCast(&target_addr), @sizeOf(c.sockaddr_in));

        var ev = c.epoll_event{
            .events = c.EPOLLIN | c.EPOLLOUT | c.EPOLLET,
            .data = .{ .u64 = idx },
        };
        _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_ADD, fd.*, &ev);
    }
    defer {
        for (sock_fds) |fd| {
            if (fd >= 0) _ = c.close(fd);
        }
    }

    var framed_msg: [4096]u8 = undefined;
    const raw_body = if (cfg.data) |d| d else "\x08\x01"; // 默认 Protobuf: field 1 = 1
    const framed_len = try proto_buf.encodeGrpcMessage(raw_body, &framed_msg);

    var events: [128]c.epoll_event = undefined;
    const start_ns = time.nanoTimestamp();
    const duration_ns = @as(u64, @intFromFloat(cfg.duration_s * 1_000_000_000.0));

    var send_times = try allocator.alloc(u64, conns_count);
    defer allocator.free(send_times);
    @memset(send_times, 0);

    while (!stop_flag.*) {
        const now = time.nanoTimestamp();
        if (now - start_ns >= duration_ns) break;

        const nfds = c.epoll_wait(epoll_fd, &events, 128, 10);
        if (nfds < 0) {
            if (std.c._errno().* == c.EINTR) continue;
            break;
        }

        for (0..@intCast(nfds)) |i| {
            const ev = events[i];
            const idx: usize = @intCast(ev.data.u64);
            const fd = sock_fds[idx];

            if ((ev.events & (c.EPOLLERR | c.EPOLLHUP)) != 0) {
                metrics.errors_connect += 1;
                continue;
            }

            if ((ev.events & c.EPOLLOUT) != 0) {
                // 发送 gRPC 5-Byte 封包消息
                send_times[idx] = time.nanoTimestamp();
                const n = c.send(fd, framed_msg[0..framed_len].ptr, framed_len, 0);
                if (n > 0) {
                    metrics.requests_sent += 1;
                }
            }

            if ((ev.events & c.EPOLLIN) != 0) {
                var recv_buf: [4096]u8 = undefined;
                const n = c.recv(fd, &recv_buf, recv_buf.len, 0);
                if (n > 0) {
                    const req_now = time.nanoTimestamp();
                    const rtt_ns = if (send_times[idx] > 0 and req_now >= send_times[idx]) req_now - send_times[idx] else 1000;
                    metrics.recordCompletion(200, rtt_ns);
                    metrics.bytes_received += @intCast(n);
                }
            }
        }
    }
}
