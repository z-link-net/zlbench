const std = @import("std");
const ws_frame = @import("../proto/websocket_frame.zig");
const metrics_mod = @import("../stats/metrics.zig");
const time = @import("../stats/time.zig");
const cli = @import("../cli.zig");
const address = @import("../proto/address.zig");
const csys = @import("csys.zig");
pub const c = csys.c;
const conn_fsm = @import("conn_fsm.zig");

pub const WsState = enum {
    DISCONNECTED,
    CONNECTING_TCP,
    HANDSHAKING_TLS,
    HANDSHAKING_WS,
    OPEN,
    CLOSING,
    CLOSED,
};

pub const WsConnection = struct {
    fd: c_int = -1,
    ssl: ?*c.SSL = null,
    ssl_ctx: ?*c.SSL_CTX = null,
    host: []const u8 = "",
    state: WsState = .DISCONNECTED,
    sec_key: [24]u8 = [_]u8{0} ** 24,
    expected_accept: [28]u8 = [_]u8{0} ** 28,
    send_buf: [4096]u8 = undefined,
    send_len: usize = 0,
    send_pos: usize = 0,
    recv_buf: [32768]u8 = undefined,
    recv_len: usize = 0,
    handshake_done: bool = false,
    last_send_ns: u64 = 0,

    pub fn init() WsConnection {
        return .{};
    }
};

/// 运行纯 Zig 原生 WebSocket 压测引擎
pub fn runWebSocketEngine(
    allocator: std.mem.Allocator,
    cfg: cli.Config,
    metrics: *metrics_mod.WorkerMetrics,
    stop_flag: *const bool,
) !void {
    const conns_count = if (cfg.connections > 0) cfg.connections else 10;
    const is_tls = cfg.url.is_tls;

    var ssl_ctx: ?*c.SSL_CTX = null;
    if (is_tls) {
        ssl_ctx = c.SSL_CTX_new(c.TLS_client_method());
        if (ssl_ctx == null) return error.SslInitFailed;
        if (cfg.verify_tls) {
            _ = c.SSL_CTX_set_verify(ssl_ctx.?, c.SSL_VERIFY_PEER, null);
            _ = c.SSL_CTX_set_default_verify_paths(ssl_ctx.?);
            if (c.SSL_CTX_get0_param(ssl_ctx.?)) |param| {
                _ = c.X509_VERIFY_PARAM_set1_host(param, cfg.url.host.ptr, cfg.url.host.len);
            }
        } else {
            c.SSL_CTX_set_verify(ssl_ctx.?, c.SSL_VERIFY_NONE, null);
        }
    }
    defer {
        if (ssl_ctx) |ctx| c.SSL_CTX_free(ctx);
    }

    const epoll_fd = c.epoll_create1(0);
    if (epoll_fd < 0) return error.EpollCreateFailed;
    defer _ = c.close(epoll_fd);

    var conns = try allocator.alloc(WsConnection, conns_count);
    defer allocator.free(conns);

    for (conns) |*conn| {
        conn.* = WsConnection.init();
    }

    // 建立所有并发 WebSocket 连接
    for (conns, 0..) |*conn, idx| {
        try startWsConnect(conn, cfg, is_tls, ssl_ctx, epoll_fd, @intCast(idx));
    }

    var events: [128]c.epoll_event = undefined;
    const start_ns = time.nanoTimestamp();
    const duration_ns = @as(u64, @intFromFloat(cfg.duration_s * 1_000_000_000.0));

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
            const conn_idx: usize = @intCast(ev.data.u64);
            const conn = &conns[conn_idx];

            if ((ev.events & (c.EPOLLERR | c.EPOLLHUP)) != 0) {
                metrics.errors_connect += 1;
                reconnectWs(conn, cfg, epoll_fd, @intCast(conn_idx));
                continue;
            }

            if ((ev.events & c.EPOLLOUT) != 0) {
                handleWsWritable(conn, cfg, metrics, epoll_fd, @intCast(conn_idx));
            }

            if ((ev.events & c.EPOLLIN) != 0) {
                handleWsReadable(conn, cfg, metrics, epoll_fd, @intCast(conn_idx));
            }
        }
    }

    // 优雅关闭
    for (conns) |*conn| {
        closeWs(conn);
    }
}

fn startWsConnect(
    conn: *WsConnection,
    cfg: cli.Config,
    is_tls: bool,
    ssl_ctx: ?*c.SSL_CTX,
    epoll_fd: c_int,
    idx: u64,
) !void {
    _ = is_tls;
    const tip = if (cfg.target_ip.len > 0) cfg.target_ip else cfg.url.host;
    const parsed = address.parseIpLiteral(tip, cfg.url.port) orelse return error.InvalidTargetIp;

    const sock_fd = c.socket(parsed.sa.ss_family, c.SOCK_STREAM | c.SOCK_NONBLOCK, 0);
    if (sock_fd < 0) return error.SocketCreationFailed;
    conn.* = WsConnection.init();
    conn.fd = sock_fd;
    conn.ssl_ctx = ssl_ctx;
    conn.host = cfg.url.host;
    conn.state = .CONNECTING_TCP;

    // TCP_NODELAY
    const one: c_int = 1;
    _ = c.setsockopt(sock_fd, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));

    // 绑定可选本地源 IP
    if (cfg.bind_ip) |bip| {
        if (address.parseBindLiteral(bip)) |b| {
            if (b.sa.ss_family == parsed.sa.ss_family) {
                _ = c.bind(sock_fd, @ptrCast(&b.sa), b.len);
            }
        }
    }

    _ = c.connect(sock_fd, @ptrCast(&parsed.sa), parsed.len);

    var ev = c.epoll_event{
        .events = c.EPOLLIN | c.EPOLLOUT | c.EPOLLET,
        .data = .{ .u64 = idx },
    };
    if (c.epoll_ctl(epoll_fd, c.EPOLL_CTL_ADD, sock_fd, &ev) < 0) {
        _ = c.close(sock_fd);
        conn.fd = -1;
        return error.EpollAddFailed;
    }
}

fn prepareWsUpgradeRequest(conn: *WsConnection, cfg: cli.Config) void {
    conn.sec_key = ws_frame.generateSecWebSocketKey();
    ws_frame.computeSecWebSocketAccept(&conn.sec_key, &conn.expected_accept);

    var req_buf: [1024]u8 = undefined;
    const req_str = std.fmt.bufPrint(
        &req_buf,
        "GET {s} HTTP/1.1\r\n" ++
            "Host: {s}:{d}\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: {s}\r\n" ++
            "Sec-WebSocket-Version: 13\r\n" ++
            "\r\n",
        .{ cfg.url.path, cfg.url.host, cfg.url.port, conn.sec_key },
    ) catch return;

    @memcpy(conn.send_buf[0..req_str.len], req_str);
    conn.send_len = req_str.len;
    conn.send_pos = 0;
}

fn flushWsSend(conn: *WsConnection) void {
    while (conn.send_pos < conn.send_len) {
        const to_send = conn.send_len - conn.send_pos;
        const n = if (conn.ssl) |s|
            c.SSL_write(s, conn.send_buf[conn.send_pos..conn.send_len].ptr, @intCast(to_send))
        else
            c.send(conn.fd, conn.send_buf[conn.send_pos..conn.send_len].ptr, to_send, 0);

        if (n <= 0) break;
        conn.send_pos += @intCast(n);
    }
}

fn sendNextWsFrame(conn: *WsConnection, cfg: cli.Config, metrics: *metrics_mod.WorkerMetrics) void {
    conn.last_send_ns = time.nanoTimestamp();
    const payload = if (cfg.data) |d| d else "ping";
    const header = ws_frame.FrameHeader{
        .fin = true,
        .opcode = .text,
        .masked = true,
        .payload_len = payload.len,
    };
    const encoded_len = ws_frame.encodeFrame(header, payload, &conn.send_buf) catch return;
    conn.send_len = encoded_len;
    conn.send_pos = 0;
    metrics.requests_sent += 1;
}

fn driveWsTlsHandshake(
    conn: *WsConnection,
    cfg: cli.Config,
    metrics: *metrics_mod.WorkerMetrics,
    epoll_fd: c_int,
    idx: u64,
) void {
    if (conn.ssl == null) return;
    switch (conn_fsm.stepTlsHandshake(conn)) {
        .done => {
            conn.state = .HANDSHAKING_WS;
            prepareWsUpgradeRequest(conn, cfg);
            flushWsSend(conn);
        },
        .want_read, .want_write => {},
        .fatal => {
            metrics.errors_connect += 1;
            reconnectWs(conn, cfg, epoll_fd, idx);
        },
    }
}

fn handleWsWritable(
    conn: *WsConnection,
    cfg: cli.Config,
    metrics: *metrics_mod.WorkerMetrics,
    epoll_fd: c_int,
    idx: u64,
) void {
    if (conn.state == .CONNECTING_TCP) {
        var sock_err: c_int = 0;
        var err_len: c.socklen_t = @sizeOf(c_int);
        if (c.getsockopt(conn.fd, c.SOL_SOCKET, c.SO_ERROR, &sock_err, &err_len) < 0 or sock_err != 0) {
            metrics.errors_connect += 1;
            reconnectWs(conn, cfg, epoll_fd, idx);
            return;
        }

        if (conn.ssl_ctx != null) {
            conn_fsm.setupClientSsl(conn, conn.ssl_ctx.?, null);
            conn.state = .HANDSHAKING_TLS;
            driveWsTlsHandshake(conn, cfg, metrics, epoll_fd, idx);
            return;
        } else {
            conn.state = .HANDSHAKING_WS;
            prepareWsUpgradeRequest(conn, cfg);
            flushWsSend(conn);
            return;
        }
    }

    if (conn.state == .HANDSHAKING_TLS) {
        driveWsTlsHandshake(conn, cfg, metrics, epoll_fd, idx);
        return;
    }

    if (conn.state == .HANDSHAKING_WS) {
        flushWsSend(conn);
        return;
    }

    if (conn.state == .OPEN) {
        flushWsSend(conn);
        if (conn.send_pos >= conn.send_len) {
            sendNextWsFrame(conn, cfg, metrics);
            flushWsSend(conn);
        }
    }
}

fn handleWsReadable(
    conn: *WsConnection,
    cfg: cli.Config,
    metrics: *metrics_mod.WorkerMetrics,
    epoll_fd: c_int,
    idx: u64,
) void {
    if (conn.state == .CONNECTING_TCP) {
        handleWsWritable(conn, cfg, metrics, epoll_fd, idx);
        return;
    }
    if (conn.state == .HANDSHAKING_TLS) {
        driveWsTlsHandshake(conn, cfg, metrics, epoll_fd, idx);
        return;
    }

    while (conn.recv_len < conn.recv_buf.len) {
        const space = conn.recv_buf.len - conn.recv_len;
        const n = if (conn.ssl) |s|
            c.SSL_read(s, conn.recv_buf[conn.recv_len..].ptr, @intCast(space))
        else
            c.recv(conn.fd, conn.recv_buf[conn.recv_len..].ptr, space, 0);

        if (n <= 0) break;
        conn.recv_len += @intCast(n);
        metrics.bytes_received += @intCast(n);
    }

    if (conn.state == .HANDSHAKING_WS) {
        const resp = conn.recv_buf[0..conn.recv_len];
        if (std.mem.indexOf(u8, resp, "\r\n\r\n")) |hdr_end| {
            if (std.mem.startsWith(u8, resp, "HTTP/1.1 101") or std.mem.startsWith(u8, resp, "HTTP/1.0 101")) {
                conn.state = .OPEN;
                conn.handshake_done = true;
                const remaining = conn.recv_len - (hdr_end + 4);
                if (remaining > 0) {
                    @memcpy(conn.recv_buf[0..remaining], conn.recv_buf[hdr_end + 4 .. conn.recv_len]);
                }
                conn.recv_len = remaining;

                // 握手成功后发送首个帧
                sendNextWsFrame(conn, cfg, metrics);
                flushWsSend(conn);
            } else {
                conn.state = .CLOSED;
                metrics.errors_connect += 1;
                reconnectWs(conn, cfg, epoll_fd, idx);
                return;
            }
        }
    }

    if (conn.state == .OPEN) {
        while (conn.recv_len >= 2) {
            const maybe_decoded = ws_frame.decodeFrameHeader(conn.recv_buf[0..conn.recv_len]) catch {
                metrics.errors_read_write += 1;
                conn.state = .CLOSED;
                reconnectWs(conn, cfg, epoll_fd, idx);
                return;
            };

            const decoded = maybe_decoded orelse break; // 头部尚未收全
            const total_frame_len = decoded.header_len + decoded.header.payload_len;
            if (conn.recv_len < total_frame_len) break; // 载荷尚未收全

            // 完整数据帧接收完成
            const now = time.nanoTimestamp();
            const rtt_ns = if (conn.last_send_ns > 0 and now >= conn.last_send_ns)
                now - conn.last_send_ns
            else
                1000;

            if (decoded.header.opcode == .close) {
                conn.state = .CLOSED;
                reconnectWs(conn, cfg, epoll_fd, idx);
                return;
            }

            metrics.recordCompletion(101, rtt_ns);

            // 压实缓冲
            if (conn.recv_len > total_frame_len) {
                @memcpy(conn.recv_buf[0 .. conn.recv_len - total_frame_len], conn.recv_buf[total_frame_len..conn.recv_len]);
            }
            conn.recv_len -= total_frame_len;

            // 接收完成触发下一个发送
            if (conn.send_pos >= conn.send_len) {
                sendNextWsFrame(conn, cfg, metrics);
                flushWsSend(conn);
            }
        }
    }
}

fn reconnectWs(conn: *WsConnection, cfg: cli.Config, epoll_fd: c_int, idx: u64) void {
    const ssl_ctx = conn.ssl_ctx;
    closeWs(conn);
    _ = startWsConnect(conn, cfg, ssl_ctx != null, ssl_ctx, epoll_fd, idx) catch {};
}

fn closeWs(conn: *WsConnection) void {
    if (conn.ssl) |s| {
        _ = c.SSL_shutdown(s);
        c.SSL_free(s);
        conn.ssl = null;
    }
    if (conn.fd >= 0) {
        _ = c.close(conn.fd);
        conn.fd = -1;
    }
    conn.state = .CLOSED;
}
