const std = @import("std");
const ws_frame = @import("../proto/websocket_frame.zig");
const metrics_mod = @import("../stats/metrics.zig");
const time = @import("../stats/time.zig");
const cli = @import("../cli.zig");
const address = @import("../proto/address.zig");
const csys = @import("csys.zig");
pub const c = csys.c;
const conn_fsm = @import("conn_fsm.zig");
const swallowed = @import("../swallowed.zig");

pub const WsState = enum {
    DISCONNECTED,
    CONNECTING_TCP,
    HANDSHAKING_TLS,
    HANDSHAKING_WS,
    OPEN,
    CLOSING,
    CLOSED,
    BACKOFF,
};

pub const WsConnection = struct {
    fd: c_int = -1,
    ssl: ?*c.SSL = null,
    ssl_ctx: ?*c.SSL_CTX = null,
    host: []const u8 = "",
    state: WsState = .DISCONNECTED,
    sec_key: [24]u8 = [_]u8{0} ** 24,
    expected_accept: [28]u8 = [_]u8{0} ** 28,
    // P0-1: 4KB → 16KB：支持更大 payload 的 WebSocket 帧（含 4 字节 mask + 帧头），避免大 payload 静默截断
    send_buf: [16384]u8 = undefined,
    send_len: usize = 0,
    send_pos: usize = 0,
    recv_buf: [32768]u8 = undefined,
    recv_len: usize = 0,
    handshake_done: bool = false,
    last_send_ns: u64 = 0,
    last_activity_ns: u64 = 0,
    // 指数退避重连（复用 conn_fsm.backoffDelayNs 计算公式）
    reconnect_attempts: u32 = 0,
    next_retry_ns: u64 = 0,
    // 限速令牌桶状态
    last_token_ns: u64 = 0,
    token_accum: f64 = 0.0,
    // ping/pong 心跳
    last_ping_ns: u64 = 0,
    ping_in_flight: bool = false,

    pub fn init() WsConnection {
        return .{};
    }
};

/// 默认连接超时：30 秒静默无活动即判定连接死并重连
const DEFAULT_TIMEOUT_NS: u64 = 30_000_000_000;
/// ping 心跳间隔：10 秒
const PING_INTERVAL_NS: u64 = 10_000_000_000;
/// pong 等待超时：5 秒无响应则判定连接死
const PONG_TIMEOUT_NS: u64 = 5_000_000_000;

/// 运行纯 Zig 原生 WebSocket 压测引擎
pub fn runWebSocketEngine(
    allocator: std.mem.Allocator,
    cfg: cli.Config,
    metrics: *metrics_mod.WorkerMetrics,
    stop_flag: *const std.atomic.Value(bool),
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
    defer for (conns) |*conn| closeWs(conn);

    // 建立所有并发 WebSocket 连接
    for (conns, 0..) |*conn, idx| {
        if (stop_flag.load(.acquire)) return;
        try startWsConnect(conn, cfg, is_tls, ssl_ctx, epoll_fd, @intCast(idx));
    }

    // 限速配置：per-connection 令牌桶（总 QPS / 连接数）
    const rate_per_conn: f64 = if (cfg.rate_limit > 0 and conns_count > 0)
        @as(f64, @floatFromInt(cfg.rate_limit)) / @as(f64, @floatFromInt(conns_count))
    else
        0.0;

    var events: [128]c.epoll_event = undefined;
    const start_ns = time.nanoTimestamp();
    const duration_ns = @as(u64, @intFromFloat(cfg.duration_s * 1_000_000_000.0));
    var last_maintain_ns = start_ns;

    while (!stop_flag.load(.acquire)) {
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
            conn.last_activity_ns = now;

            if ((ev.events & (c.EPOLLERR | c.EPOLLHUP)) != 0) {
                metrics.errors_connect += 1;
                reconnectWs(conn, cfg, epoll_fd, @intCast(conn_idx));
                continue;
            }

            if ((ev.events & c.EPOLLOUT) != 0) {
                handleWsWritable(conn, cfg, metrics, epoll_fd, @intCast(conn_idx), rate_per_conn);
            }

            if ((ev.events & c.EPOLLIN) != 0) {
                handleWsReadable(conn, cfg, metrics, epoll_fd, @intCast(conn_idx));
            }
        }

        // 周期性维护（~10Hz）：退避到期重连 + 超时检测 + ping 心跳
        if (now - last_maintain_ns >= 100_000_000) {
            last_maintain_ns = now;
            for (conns, 0..) |*conn, idx| {
                maintainWs(conn, cfg, metrics, epoll_fd, @intCast(idx), now, rate_per_conn);
            }
        }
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
    // 退避门：CLOSED 状态视为重连，需先过退避
    if (conn.state == .CLOSED) {
        conn.reconnect_attempts += 1;
        conn.next_retry_ns = time.nanoTimestamp() + conn_fsm.backoffDelayNs(conn.reconnect_attempts);
        if (time.nanoTimestamp() < conn.next_retry_ns) {
            conn.state = .BACKOFF;
            return;
        }
    }

    const tip = if (cfg.target_ip.len > 0) cfg.target_ip else cfg.url.host;
    const parsed = address.parseIpLiteral(tip, cfg.url.port) orelse return error.InvalidTargetIp;

    const sock_fd = c.socket(parsed.sa.ss_family, c.SOCK_STREAM | c.SOCK_NONBLOCK, 0);
    if (sock_fd < 0) return error.SocketCreationFailed;
    const saved_ssl_ctx = conn.ssl_ctx;
    conn.* = WsConnection.init();
    conn.fd = sock_fd;
    conn.ssl_ctx = if (saved_ssl_ctx != null) saved_ssl_ctx else ssl_ctx;
    conn.host = cfg.url.host;
    conn.state = .CONNECTING_TCP;
    conn.last_activity_ns = time.nanoTimestamp();

    // TCP_NODELAY
    const one: c_int = 1;
    _ = c.setsockopt(sock_fd, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));
    // P3-14: TCP Fast Open
    if (cfg.tcp_fast_open) {
        _ = c.setsockopt(sock_fd, c.IPPROTO_TCP, 29, &one, @sizeOf(c_int)); // TCP_FASTOPEN_CONNECT=29
    }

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
    // P0-2: 全部发送完毕后重置缓冲，让后续帧从 0 开始追加
    if (conn.send_pos >= conn.send_len) {
        conn.send_len = 0;
        conn.send_pos = 0;
    }
}

/// 令牌桶限速检查：返回 true 表示获得令牌可发送
fn tryAcquireToken(conn: *WsConnection, rate_per_conn: f64) bool {
    if (rate_per_conn <= 0.0) return true;
    const now = time.nanoTimestamp();
    if (conn.last_token_ns == 0) conn.last_token_ns = now;
    const elapsed_s = @as(f64, @floatFromInt(now - conn.last_token_ns)) / 1_000_000_000.0;
    conn.token_accum += elapsed_s * rate_per_conn;
    // 封顶令牌数，允许积累最多 1 秒的令牌
    if (conn.token_accum > rate_per_conn) conn.token_accum = rate_per_conn;
    conn.last_token_ns = now;
    if (conn.token_accum >= 1.0) {
        conn.token_accum -= 1.0;
        return true;
    }
    return false;
}

fn sendNextWsFrame(conn: *WsConnection, cfg: cli.Config, metrics: *metrics_mod.WorkerMetrics, rate_per_conn: f64) void {
    // 限速检查：令牌不足时不发送
    if (!tryAcquireToken(conn, rate_per_conn)) return;

    conn.last_send_ns = time.nanoTimestamp();
    conn.ping_in_flight = false; // 正常帧清除 ping 等待
    // P2-8: --payload-size 支持——生成指定大小的随机载荷
    var payload_buf: [16384]u8 = undefined;
    const payload = blk: {
        if (cfg.data) |d| break :blk d;
        if (cfg.payload_size > 0) {
            const sz = @min(cfg.payload_size, payload_buf.len);
            // 伪随机填充（确定性：基于 fd + 时间戳避免可预测模式）
            const seed = @as(u64, @intCast(conn.fd)) ^ @as(u64, @bitCast(time.nanoTimestamp()));
            var prng = std.Random.DefaultPrng.init(seed);
            prng.random().bytes(payload_buf[0..sz]);
            break :blk payload_buf[0..sz];
        }
        break :blk "ping";
    };
    const header = ws_frame.FrameHeader{
        .fin = true,
        .opcode = .text,
        .masked = true,
        .payload_len = payload.len,
    };
    // P0-2: 追加到 send_buf 尾部（而非覆盖），支持批量编码多帧
    const avail = conn.send_buf.len - conn.send_len;
    if (avail < payload.len + 14) return; // 空间不足，等下一轮 flush
    const encoded_len = ws_frame.encodeFrame(header, payload, conn.send_buf[conn.send_len..]) catch return;
    conn.send_len += encoded_len;
    metrics.requests_sent += 1;
}

/// 发送 WebSocket ping 控制帧
fn sendWsPing(conn: *WsConnection) void {
    conn.last_ping_ns = time.nanoTimestamp();
    conn.ping_in_flight = true;
    const header = ws_frame.FrameHeader{
        .fin = true,
        .opcode = .ping,
        .masked = true,
        .payload_len = 0,
    };
    // P0-2: 追加到 send_buf 尾部，与 sendNextWsFrame 一致的批量模式
    const avail = conn.send_buf.len - conn.send_len;
    if (avail < 14) return;
    const encoded_len = ws_frame.encodeFrame(header, "", conn.send_buf[conn.send_len..]) catch return;
    conn.send_len += encoded_len;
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
    rate_per_conn: f64,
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
        // P0-2: 批量编码——一次 EPOLLOUT 尽量填满 send_buf 再 flush，减少 per-frame send 系统调用
        while (conn.send_pos >= conn.send_len and conn.send_len < conn.send_buf.len / 2) {
            sendNextWsFrame(conn, cfg, metrics, rate_per_conn);
            if (conn.send_len == 0) break; // 限速或编码失败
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
        handleWsWritable(conn, cfg, metrics, epoll_fd, idx, 0.0);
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

                // 握手成功后重置退避计数
                conn.reconnect_attempts = 0;
                // 握手成功后发送首个帧
                sendNextWsFrame(conn, cfg, metrics, 0.0);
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

            // pong 响应：清除 ping 等待状态
            if (decoded.header.opcode == .pong) {
                conn.ping_in_flight = false;
            } else if (decoded.header.opcode == .close) {
                conn.state = .CLOSED;
                reconnectWs(conn, cfg, epoll_fd, idx);
                return;
            }

            // text/binary 帧记录完成
            if (decoded.header.opcode == .text or decoded.header.opcode == .binary) {
                const rtt_ns = if (conn.last_send_ns > 0 and now >= conn.last_send_ns)
                    now - conn.last_send_ns
                else
                    1000;
                metrics.recordCompletion(101, rtt_ns);
            }

            // 压实缓冲
            if (conn.recv_len > total_frame_len) {
                @memcpy(conn.recv_buf[0 .. conn.recv_len - total_frame_len], conn.recv_buf[total_frame_len..conn.recv_len]);
            }
            conn.recv_len -= total_frame_len;

            // 接收完成触发下一个发送（批量模式：追加到 send_buf 尾部）
            if (conn.send_pos >= conn.send_len and conn.send_len < conn.send_buf.len / 2) {
                sendNextWsFrame(conn, cfg, metrics, 0.0);
                flushWsSend(conn);
            }
        }
    }
}

/// 周期性维护：退避到期重连 + 超时检测 + ping 心跳
fn maintainWs(
    conn: *WsConnection,
    cfg: cli.Config,
    metrics: *metrics_mod.WorkerMetrics,
    epoll_fd: c_int,
    idx: u64,
    now: u64,
    rate_per_conn: f64,
) void {
    // 退避到期：尝试重连
    if (conn.state == .BACKOFF) {
        if (now >= conn.next_retry_ns) {
            startWsConnect(conn, cfg, conn.ssl_ctx != null, conn.ssl_ctx, epoll_fd, idx) catch { swallowed.note(.ws_connect); };
        }
        return;
    }

    // 超时检测：曾经活动过且超过 DEFAULT_TIMEOUT_NS 无活动
    if (conn.state == .CONNECTING_TCP or conn.state == .HANDSHAKING_TLS or
        conn.state == .HANDSHAKING_WS or conn.state == .OPEN)
    {
        if (conn.last_activity_ns != 0 and now - conn.last_activity_ns > DEFAULT_TIMEOUT_NS) {
            metrics.errors_timeout += 1;
            reconnectWs(conn, cfg, epoll_fd, idx);
            return;
        }
    }

    // ping 心跳：OPEN 状态下周期性发送 ping
    if (conn.state == .OPEN) {
        // pong 超时：ping 发出后 PONG_TIMEOUT_NS 无 pong 响应则判定连接死
        if (conn.ping_in_flight and now - conn.last_ping_ns > PONG_TIMEOUT_NS) {
            metrics.errors_timeout += 1;
            reconnectWs(conn, cfg, epoll_fd, idx);
            return;
        }

        // 定期发送 ping
        if (!conn.ping_in_flight and now - conn.last_ping_ns > PING_INTERVAL_NS) {
            // 仅当没有待发送的数据帧时才发 ping
            if (conn.send_pos >= conn.send_len) {
                sendWsPing(conn);
                flushWsSend(conn);
            }
        }

        // 限速下：如果令牌可用，主动驱动发送
        if (rate_per_conn > 0.0 and conn.send_pos >= conn.send_len) {
            sendNextWsFrame(conn, cfg, metrics, rate_per_conn);
            flushWsSend(conn);
        }
    }
}

fn reconnectWs(conn: *WsConnection, cfg: cli.Config, epoll_fd: c_int, idx: u64) void {
    const ssl_ctx = conn.ssl_ctx;
    closeWs(conn);
    // 退避门：CLOSED 状态进入 startWsConnect 时会检查退避
    _ = startWsConnect(conn, cfg, ssl_ctx != null, ssl_ctx, epoll_fd, idx) catch { swallowed.note(.ws_connect); };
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
