const std = @import("std");
const proto_buf = @import("../proto/protobuf.zig");
const hpack = @import("../proto/hpack.zig");
const metrics_mod = @import("../stats/metrics.zig");
const time = @import("../stats/time.zig");
const cli = @import("../cli.zig");
const address = @import("../proto/address.zig");
const csys = @import("csys.zig");
pub const c = csys.c;
const conn_fsm = @import("conn_fsm.zig");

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
    data_loss = 15,
    unavailable = 14,
    unauthenticated = 16,
};

// ============================================================================
// gRPC over HTTP/2 (h2c prior-knowledge 及 TLS h2) 引擎
//
// 遵循:
//   - RFC 7540 §3.5 连接前言 + SETTINGS 交换
//   - RFC 7540 §6     HEADERS/DATA/SETTINGS/PING/GOAWAY 帧
//   - 一元 RPC: HEADERS(:method POST, content-type: application/grpc) + DATA(grpc 5 字节封包, END_STREAM)
//   - 完成事件以响应流 END_STREAM 为准；:status 由 HPACK 解析，
//     grpc-status 从 trailer 字面量提取（非 0 计为失败，通过 recordFailureAt 记录，保持守恒性）
//   - TLS (grpcs://) 支持 ALPN "h2" 及非阻塞握手状态机
// ============================================================================

const H2_PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";

const FRAME_DATA = 0x0;
const FRAME_HEADERS = 0x1;
const FRAME_SETTINGS = 0x4;
const FRAME_PING = 0x6;
const FRAME_GOAWAY = 0x7;
const FLAG_END_STREAM = 0x1;
const FLAG_END_HEADERS = 0x4;
const FLAG_ACK = 0x1;

/// 写 9 字节 HTTP/2 帧头
fn writeH2Header(dst: []u8, length: u32, ftype: u8, flags: u8, stream_id: u32) void {
    dst[0] = @intCast((length >> 16) & 0xFF);
    dst[1] = @intCast((length >> 8) & 0xFF);
    dst[2] = @intCast(length & 0xFF);
    dst[3] = ftype;
    dst[4] = flags;
    std.mem.writeInt(u32, dst[5..9], stream_id & 0x7FFFFFFF, .big);
}

const ConnPhase = enum {
    connecting, // 非阻塞 TCP 握手中
    handshaking_tls, // TLS 握手中
    preface, // 前言 + SETTINGS + 首个 RPC 未发完
    ready, // 可发起下一条流
    awaiting, // 有流在途，等待响应
    dead, // 连接损坏，等待重连
};

const GrpcConn = struct {
    fd: c_int = -1,
    ssl: ?*c.SSL = null,
    ssl_ctx: ?*c.SSL_CTX = null,
    host: []const u8 = "",
    phase: ConnPhase = .connecting,
    send_buf: [8192]u8 = undefined,
    send_len: usize = 0,
    send_pos: usize = 0,
    recv_buf: [16384]u8 = undefined,
    recv_len: usize = 0,
    next_stream_id: u32 = 1,
    open_sid: u32 = 0,
    stream_start_ns: u64 = 0,
    last_status: u16 = 200,
    stream_is_failed: bool = false,
    req_sent: bool = false,
};

/// 在途 HEADERS+DATA 帧对（每条流复用同一封包体）
const RequestFrames = struct {
    headers_block: [2048]u8 = undefined,
    headers_len: usize = 0,
    framed_msg: [4096]u8 = undefined,
    framed_len: usize = 0,
};

/// 组装并排队一条 unary RPC 的 HEADERS + DATA 帧
fn queueRpc(conn: *GrpcConn, rf: *const RequestFrames) bool {
    if (conn.next_stream_id > 0x7FFFFFF0) {
        conn.phase = .dead; // 流号耗尽：交给重连逻辑
        return false;
    }
    const sid = conn.next_stream_id;
    conn.next_stream_id += 2;

    var pos: usize = conn.send_len;
    if (pos + 9 + rf.headers_len + 9 + rf.framed_len > conn.send_buf.len) return false;

    // HEADERS: END_HEADERS（不带 END_STREAM，随后 DATA 结束流）
    writeH2Header(conn.send_buf[pos..][0..9], @intCast(rf.headers_len), FRAME_HEADERS, FLAG_END_HEADERS, sid);
    pos += 9;
    @memcpy(conn.send_buf[pos .. pos + rf.headers_len], rf.headers_block[0..rf.headers_len]);
    pos += rf.headers_len;

    // DATA: END_STREAM
    writeH2Header(conn.send_buf[pos..][0..9], @intCast(rf.framed_len), FRAME_DATA, FLAG_END_STREAM, sid);
    pos += 9;
    @memcpy(conn.send_buf[pos .. pos + rf.framed_len], rf.framed_msg[0..rf.framed_len]);
    pos += rf.framed_len;

    conn.send_len = pos;
    conn.open_sid = sid;
    conn.stream_start_ns = time.nanoTimestamp();
    conn.last_status = 200;
    conn.stream_is_failed = false;
    conn.req_sent = false;
    return true;
}

fn prepareGrpcPreface(conn: *GrpcConn, rf: *const RequestFrames) void {
    var pos: usize = 0;
    @memcpy(conn.send_buf[0..H2_PREFACE.len], H2_PREFACE);
    pos = H2_PREFACE.len;
    writeH2Header(conn.send_buf[pos..][0..9], 0, FRAME_SETTINGS, 0, 0);
    pos += 9;
    conn.send_len = pos;
    conn.send_pos = 0;
    if (!queueRpc(conn, rf)) {
        conn.phase = .dead;
        return;
    }
    conn.phase = .awaiting;
}

fn flushSend(conn: *GrpcConn) void {
    while (conn.send_pos < conn.send_len) {
        const to_send = conn.send_len - conn.send_pos;
        const n = if (conn.ssl) |s|
            c.SSL_write(s, conn.send_buf[conn.send_pos..conn.send_len].ptr, @intCast(to_send))
        else
            c.send(conn.fd, conn.send_buf[conn.send_pos..conn.send_len].ptr, to_send, 0);

        if (n <= 0) break; // EAGAIN：由下一个 EPOLLOUT 继续
        conn.send_pos += @intCast(n);
    }
}

fn checkGrpcReqSent(conn: *GrpcConn, metrics: *metrics_mod.WorkerMetrics) void {
    if (!conn.req_sent and conn.send_pos >= conn.send_len and conn.open_sid > 0) {
        conn.req_sent = true;
        metrics.requests_sent += 1;
    }
}

fn sendSmall(conn: *GrpcConn, bytes: []const u8) void {
    _ = if (conn.ssl) |s|
        c.SSL_write(s, bytes.ptr, @intCast(bytes.len))
    else
        c.send(conn.fd, bytes.ptr, bytes.len, 0);
}

/// best-effort 从 trailer/headers 头块中提取 grpc-status 值（HPACK 字面量名以 ASCII 原样出现）
fn extractGrpcStatus(block: []const u8) ?u32 {
    const marker = "grpc-status";
    const idx = std.mem.indexOf(u8, block, marker) orelse return null;
    var p = idx + marker.len;
    if (p >= block.len) return null;
    // 跳过字面量长度前缀与非数字字节，抓取最多 10 位数字
    var digits_start: ?usize = null;
    const limit = @min(block.len, p + 16);
    while (p < limit) : (p += 1) {
        const ch = block[p];
        if (std.ascii.isDigit(ch)) {
            if (digits_start == null) digits_start = p;
        } else if (digits_start != null) {
            break;
        }
    }
    const ds = digits_start orelse return null;
    var de = ds;
    while (de < block.len and std.ascii.isDigit(block[de])) : (de += 1) {}
    return std.fmt.parseInt(u32, block[ds..de], 10) catch null;
}

pub fn runGrpcEngine(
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

    // ===== 预生成 gRPC 请求内容 =====
    var rf = RequestFrames{};
    const raw_body = if (cfg.data) |d| d else "\x08\x01"; // 默认 Protobuf: field 1 = 1
    rf.framed_len = proto_buf.encodeGrpcMessage(raw_body, &rf.framed_msg) catch return error.PayloadTooLarge;

    // :authority 允许带端口；path 直接取 URL path（gRPC 方法名，如 /greeter.Greeter/SayHello）
    var authority_buf: [280]u8 = undefined;
    const authority = std.fmt.bufPrint(&authority_buf, "{s}:{d}", .{ cfg.url.host, cfg.url.port }) catch cfg.url.host;
    const path = if (cfg.url.path.len > 0) cfg.url.path else "/";
    rf.headers_len = hpack.Hpack.encodeRequest(
        &rf.headers_block,
        "POST",
        authority,
        path,
        cfg.url.is_tls,
        &.{
            "content-type:application/grpc+proto",
            "te:trailers",
            "user-agent:zlbench",
        },
        rf.framed_len,
    ) catch return error.HeadersTooLarge;

    // ===== 建立连接 =====
    const conns = try allocator.alloc(GrpcConn, conns_count);
    defer allocator.free(conns);
    for (conns) |*conn| conn.* = .{};

    const tip = if (cfg.target_ip.len > 0) cfg.target_ip else cfg.url.host;
    const parsed = address.parseIpLiteral(tip, cfg.url.port) orelse return error.InvalidTargetIp;

    for (conns, 0..) |*conn, idx| {
        try openGrpcConn(conn, cfg, parsed, ssl_ctx, epoll_fd, @intCast(idx));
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
            const cidx: usize = @intCast(ev.data.u64);
            const conn = &conns[cidx];

            if ((ev.events & (c.EPOLLERR | c.EPOLLHUP)) != 0) {
                metrics.errors_connect += 1;
                closeGrpcConn(conn);
                openGrpcConn(conn, cfg, parsed, ssl_ctx, epoll_fd, @intCast(cidx)) catch {};
                continue;
            }

            if ((ev.events & c.EPOLLOUT) != 0) {
                if (conn.phase == .connecting) {
                    var sock_err: c_int = 0;
                    var err_len: c.socklen_t = @sizeOf(c_int);
                    if (c.getsockopt(conn.fd, c.SOL_SOCKET, c.SO_ERROR, &sock_err, &err_len) < 0 or sock_err != 0) {
                        metrics.errors_connect += 1;
                        closeGrpcConn(conn);
                        openGrpcConn(conn, cfg, parsed, ssl_ctx, epoll_fd, @intCast(cidx)) catch {};
                        continue;
                    }
                    if (conn.ssl_ctx != null) {
                        conn_fsm.setupClientSsl(conn, conn.ssl_ctx.?, "\x02h2");
                        conn.phase = .handshaking_tls;
                        driveGrpcTlsHandshake(conn, &rf, cfg, parsed, ssl_ctx, epoll_fd, @intCast(cidx), metrics);
                    } else {
                        conn.phase = .preface;
                        prepareGrpcPreface(conn, &rf);
                        flushSend(conn);
                        checkGrpcReqSent(conn, metrics);
                    }
                } else if (conn.phase == .handshaking_tls) {
                    driveGrpcTlsHandshake(conn, &rf, cfg, parsed, ssl_ctx, epoll_fd, @intCast(cidx), metrics);
                } else if (conn.phase == .ready) {
                    if (queueRpc(conn, &rf)) {
                        conn.phase = .awaiting;
                        flushSend(conn);
                        checkGrpcReqSent(conn, metrics);
                    }
                } else {
                    flushSend(conn);
                    checkGrpcReqSent(conn, metrics);
                }
            }

            if ((ev.events & c.EPOLLIN) != 0) {
                if (conn.phase == .connecting) {
                    continue;
                } else if (conn.phase == .handshaking_tls) {
                    driveGrpcTlsHandshake(conn, &rf, cfg, parsed, ssl_ctx, epoll_fd, @intCast(cidx), metrics);
                } else {
                    drainResponses(conn, metrics);
                }
            }
        }
    }

    for (conns) |*conn| closeGrpcConn(conn);
}

fn driveGrpcTlsHandshake(
    conn: *GrpcConn,
    rf: *const RequestFrames,
    cfg: cli.Config,
    parsed: address.SockAddr,
    ssl_ctx: ?*c.SSL_CTX,
    epoll_fd: c_int,
    cidx: u64,
    metrics: *metrics_mod.WorkerMetrics,
) void {
    if (conn.ssl == null) return;
    switch (conn_fsm.stepTlsHandshake(conn)) {
        .done => {
            conn.phase = .preface;
            prepareGrpcPreface(conn, rf);
            flushSend(conn);
            checkGrpcReqSent(conn, metrics);
        },
        .want_read, .want_write => {},
        .fatal => {
            metrics.errors_connect += 1;
            closeGrpcConn(conn);
            openGrpcConn(conn, cfg, parsed, ssl_ctx, epoll_fd, cidx) catch {};
        },
    }
}

fn openGrpcConn(conn: *GrpcConn, cfg: cli.Config, parsed: address.SockAddr, ssl_ctx: ?*c.SSL_CTX, epoll_fd: c_int, idx: u64) !void {
    const fd = c.socket(parsed.sa.ss_family, c.SOCK_STREAM | c.SOCK_NONBLOCK, 0);
    if (fd < 0) return error.SocketCreationFailed;
    conn.* = .{
        .fd = fd,
        .ssl_ctx = ssl_ctx,
        .host = cfg.url.host,
        .phase = .connecting,
    };

    const one: c_int = 1;
    _ = c.setsockopt(fd, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));

    if (cfg.bind_ip) |bip| {
        if (address.parseBindLiteral(bip)) |b| {
            if (b.sa.ss_family == parsed.sa.ss_family) {
                _ = c.bind(fd, @ptrCast(&b.sa), b.len);
            }
        }
    }

    _ = c.connect(fd, @ptrCast(&parsed.sa), parsed.len);

    var ev = c.epoll_event{
        .events = c.EPOLLIN | c.EPOLLOUT | c.EPOLLET,
        .data = .{ .u64 = idx },
    };
    if (c.epoll_ctl(epoll_fd, c.EPOLL_CTL_ADD, fd, &ev) < 0) {
        _ = c.close(fd);
        conn.fd = -1;
        return error.EpollAddFailed;
    }
}

fn closeGrpcConn(conn: *GrpcConn) void {
    if (conn.ssl) |s| {
        _ = c.SSL_shutdown(s);
        c.SSL_free(s);
        conn.ssl = null;
    }
    if (conn.fd >= 0) {
        _ = c.close(conn.fd);
        conn.fd = -1;
    }
    conn.phase = .dead;
}

fn drainResponses(conn: *GrpcConn, metrics: *metrics_mod.WorkerMetrics) void {
    // 读取直到 EAGAIN
    while (true) {
        if (conn.recv_len >= conn.recv_buf.len) {
            // 帧解析跟不上：丢弃半缓冲并计错，防止永久错位（fail-closed 简化）
            conn.recv_len = 0;
            metrics.recordReadWriteErrorAt(time.nanoTimestamp());
            break;
        }
        const space = conn.recv_buf.len - conn.recv_len;
        const n = if (conn.ssl) |s|
            c.SSL_read(s, conn.recv_buf[conn.recv_len..].ptr, @intCast(space))
        else
            c.recv(conn.fd, conn.recv_buf[conn.recv_len..].ptr, space, 0);

        if (n <= 0) break;
        conn.recv_len += @intCast(n);
        metrics.bytes_received += @intCast(n);
    }

    // 逐帧解析
    var pos: usize = 0;
    while (pos + 9 <= conn.recv_len) {
        const frame_len: u32 = (@as(u32, conn.recv_buf[pos]) << 16) | (@as(u32, conn.recv_buf[pos + 1]) << 8) | @as(u32, conn.recv_buf[pos + 2]);
        const ftype = conn.recv_buf[pos + 3];
        const flags = conn.recv_buf[pos + 4];
        const sid = std.mem.readInt(u32, conn.recv_buf[pos + 5 ..][0..4], .big) & 0x7FFFFFFF;

        if (pos + 9 + frame_len > conn.recv_len) break; // 帧未收全
        const payload = conn.recv_buf[pos + 9 .. pos + 9 + @as(usize, frame_len)];

        if (ftype == FRAME_SETTINGS and (flags & FLAG_ACK) == 0) {
            // 回 SETTINGS ACK
            var ack: [9]u8 = undefined;
            writeH2Header(&ack, 0, FRAME_SETTINGS, FLAG_ACK, 0);
            sendSmall(conn, &ack);
        } else if (ftype == FRAME_PING and (flags & FLAG_ACK) == 0) {
            var pong: [17]u8 = undefined;
            writeH2Header(&pong, 8, FRAME_PING, FLAG_ACK, 0);
            @memcpy(pong[9..17], payload[0..@min(8, payload.len)]);
            sendSmall(conn, &pong);
        } else if (ftype == FRAME_GOAWAY) {
            metrics.errors_connect += 1;
            conn.phase = .dead;
        } else if ((ftype == FRAME_HEADERS or ftype == FRAME_DATA) and sid > 0 and sid == conn.open_sid) {
            if (ftype == FRAME_HEADERS) {
                const st = hpack.Hpack.parseStatus(payload);
                if (st != 0) {
                    conn.last_status = st;
                    if (st >= 400) conn.stream_is_failed = true;
                }
                // trailer 里的 grpc-status 非 0 计为业务失败
                if (extractGrpcStatus(payload)) |gs| {
                    if (gs != 0) conn.stream_is_failed = true;
                }
            }
            if ((flags & FLAG_END_STREAM) != 0) {
                const t_now = time.nanoTimestamp();
                const rtt_ns = if (conn.stream_start_ns > 0 and t_now >= conn.stream_start_ns) t_now - conn.stream_start_ns else 1000;
                if (conn.stream_is_failed) {
                    metrics.recordFailureAt(rtt_ns, t_now);
                } else {
                    metrics.recordCompletion(conn.last_status, rtt_ns);
                }
                conn.open_sid = 0;
                conn.phase = .ready;
            }
        }
        pos += 9 + @as(usize, frame_len);
    }

    // 压实缓冲：保留未解析尾部
    if (pos > 0) {
        if (pos < conn.recv_len) {
            @memcpy(conn.recv_buf[0 .. conn.recv_len - pos], conn.recv_buf[pos..conn.recv_len]);
        }
        conn.recv_len -= pos;
    }
}

test "gRPC h2 frame header encode roundtrip" {
    var hdr: [9]u8 = undefined;
    writeH2Header(&hdr, 0x010203, FRAME_HEADERS, FLAG_END_HEADERS, 0x11223344);
    try std.testing.expectEqual(@as(u8, 0x01), hdr[0]);
    try std.testing.expectEqual(@as(u8, 0x02), hdr[1]);
    try std.testing.expectEqual(@as(u8, 0x03), hdr[2]);
    try std.testing.expectEqual(FRAME_HEADERS, hdr[3]);
    // 流 ID 最高位必须清零
    const sid = std.mem.readInt(u32, hdr[5..9], .big);
    try std.testing.expectEqual(@as(u32, 0x11223344), sid);
}

test "gRPC trailer grpc-status best-effort extraction" {
    // 模拟 HPACK 字面量 trailer 块中出现的 grpc-status: 5
    const block = "\x00\x0b" ++ "grpc-status" ++ "\x01" ++ "5";
    try std.testing.expectEqual(@as(?u32, 5), extractGrpcStatus(block));
    try std.testing.expectEqual(@as(?u32, null), extractGrpcStatus("nothing-here"));
}
