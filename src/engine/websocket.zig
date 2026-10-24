const std = @import("std");
const ws_frame = @import("../proto/websocket_frame.zig");
const metrics_mod = @import("../stats/metrics.zig");
const time = @import("../stats/time.zig");
const cli = @import("../cli.zig");
const address = @import("../proto/address.zig");

pub const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("netinet/tcp.h");
    @cInclude("arpa/inet.h");
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("sys/epoll.h");
    @cInclude("errno.h");
    @cInclude("openssl/ssl.h");
    @cInclude("openssl/err.h");
});

pub const WsState = enum {
    DISCONNECTED,
    CONNECTING,
    HANDSHAKING,
    OPEN,
    CLOSING,
    CLOSED,
};

pub const WsConnection = struct {
    fd: c_int = -1,
    ssl: ?*c.SSL = null,
    state: WsState = .DISCONNECTED,
    sec_key: [24]u8 = [_]u8{0} ** 24,
    expected_accept: [28]u8 = [_]u8{0} ** 28,
    send_buf: [4096]u8 = undefined,
    send_len: usize = 0,
    send_pos: usize = 0,
    recv_buf: [8192]u8 = undefined,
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
        // M1: --verify-tls 时启用证书链 + 主机名校验，默认不校验以保持自签名兼容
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
                reconnectWs(conn, cfg, is_tls, ssl_ctx, epoll_fd, @intCast(conn_idx));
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
    // 双栈解析目标地址（fail-closed：解析失败即报错，杜绝旧实现 memcpy 越界 panic 与
    // "AF_INET6 套接字填 sockaddr_in" 的族/结构不一致错误）
    const tip = if (cfg.target_ip.len > 0) cfg.target_ip else cfg.url.host;
    const parsed = address.parseIpLiteral(tip, cfg.url.port) orelse return error.InvalidTargetIp;

    const sock_fd = c.socket(parsed.sa.ss_family, c.SOCK_STREAM | c.SOCK_NONBLOCK, 0);
    if (sock_fd < 0) return error.SocketCreationFailed;
    conn.fd = sock_fd;
    conn.state = .CONNECTING;

    // TCP_NODELAY
    const one: c_int = 1;
    _ = c.setsockopt(sock_fd, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));

    // 绑定可选本地源 IP（地址族必须与目标一致，否则跳过绑定而不是绑错族）
    if (cfg.bind_ip) |bip| {
        if (address.parseBindLiteral(bip)) |b| {
            if (b.sa.ss_family == parsed.sa.ss_family) {
                _ = c.bind(sock_fd, @ptrCast(&b.sa), b.len);
            }
        }
    }

    _ = c.connect(sock_fd, @ptrCast(&parsed.sa), parsed.len);

    if (is_tls) {
        conn.ssl = c.SSL_new(ssl_ctx.?);
        _ = c.SSL_set_fd(conn.ssl.?, sock_fd);
        // SNI：带长度守卫拷贝主机名，过长直接省略（旧实现对 64B 栈缓冲无校验 memcpy，可 panic）
        var sni_buf: [256]u8 = undefined;
        const sni_host = cfg.url.host;
        if (sni_host.len > 0 and sni_host.len < sni_buf.len) {
            @memcpy(sni_buf[0..sni_host.len], sni_host);
            sni_buf[sni_host.len] = 0;
            _ = c.SSL_set_tlsext_host_name(conn.ssl.?, &sni_buf);
        }
    }

    var ev = c.epoll_event{
        .events = c.EPOLLIN | c.EPOLLOUT | c.EPOLLET,
        .data = .{ .u64 = idx },
    };
    _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_ADD, sock_fd, &ev);
}

fn handleWsWritable(
    conn: *WsConnection,
    cfg: cli.Config,
    metrics: *metrics_mod.WorkerMetrics,
    epoll_fd: c_int,
    idx: u64,
) void {
    _ = epoll_fd;
    _ = idx;
    if (conn.state == .CONNECTING) {
        // 完成 TCP 连接建立，构造并发送 HTTP Upgrade 握手请求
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
        conn.state = .HANDSHAKING;
    }

    // 刷写待发送缓冲区 (握手报文 或 WebSocket 数据帧)
    while (conn.send_pos < conn.send_len) {
        const n = if (conn.ssl) |s|
            c.SSL_write(s, conn.send_buf[conn.send_pos..conn.send_len].ptr, @intCast(conn.send_len - conn.send_pos))
        else
            c.send(conn.fd, conn.send_buf[conn.send_pos..conn.send_len].ptr, conn.send_len - conn.send_pos, 0);

        if (n <= 0) break;
        conn.send_pos += @intCast(n);
    }

    // 如果处于 OPEN 状态且写缓冲已空，按压测节奏准备下一个 WebSocket Ping/Text 帧
    if (conn.state == .OPEN and conn.send_pos >= conn.send_len) {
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
}

fn handleWsReadable(
    conn: *WsConnection,
    cfg: cli.Config,
    metrics: *metrics_mod.WorkerMetrics,
    epoll_fd: c_int,
    idx: u64,
) void {
    _ = cfg;
    _ = epoll_fd;
    _ = idx;
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = if (conn.ssl) |s|
            c.SSL_read(s, &tmp, tmp.len)
        else
            c.recv(conn.fd, &tmp, tmp.len, 0);

        if (n <= 0) break;
        const bytes_read: usize = @intCast(n);

        if (conn.state == .HANDSHAKING) {
            // 解析 101 Switching Protocols
            if (conn.recv_len + bytes_read <= conn.recv_buf.len) {
                @memcpy(conn.recv_buf[conn.recv_len .. conn.recv_len + bytes_read], tmp[0..bytes_read]);
                conn.recv_len += bytes_read;
            }
            const resp = conn.recv_buf[0..conn.recv_len];
            if (std.mem.indexOf(u8, resp, "\r\n\r\n")) |hdr_end| {
                if (std.mem.startsWith(u8, resp, "HTTP/1.1 101") or std.mem.startsWith(u8, resp, "HTTP/1.0 101")) {
                    conn.state = .OPEN;
                    conn.recv_len = 0; // 重置进入 WebSocket 帧解析
                    _ = hdr_end;
                } else {
                    conn.state = .CLOSED;
                    metrics.errors_connect += 1;
                }
            }
        } else if (conn.state == .OPEN) {
            // 解析 WebSocket 数据帧
            const maybe_hdr = ws_frame.decodeFrameHeader(tmp[0..bytes_read]) catch null;
            if (maybe_hdr) |dh| {
                const now = time.nanoTimestamp();
                if (conn.last_send_ns > 0 and now >= conn.last_send_ns) {
                    const rtt_ns = now - conn.last_send_ns;
                    metrics.recordCompletion(101, rtt_ns);
                    metrics.bytes_received += bytes_read;
                }
                _ = dh;
            }
        }
    }
}

fn reconnectWs(conn: *WsConnection, cfg: cli.Config, is_tls: bool, ssl_ctx: ?*c.SSL_CTX, epoll_fd: c_int, idx: u64) void {
    closeWs(conn);
    _ = startWsConnect(conn, cfg, is_tls, ssl_ctx, epoll_fd, idx) catch {};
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
