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
const swallowed = @import("../swallowed.zig");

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
//   - P0 改进：指数退避重连 + 连接级超时检测 + 令牌桶限速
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

/// 默认连接超时：30 秒静默无活动即判定连接死并重连
const DEFAULT_TIMEOUT_NS: u64 = 30_000_000_000;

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
    backoff, // 指数退避中，等待到期重连
};

// P2-9: gRPC 调用类型
const RpcType = enum {
    unary, // 一元 RPC：单请求单响应
    server_streaming, // 服务端流：单请求多响应
    client_streaming, // 客户端流：多请求单响应
};

const GrpcConn = struct {
    fd: c_int = -1,
    ssl: ?*c.SSL = null,
    ssl_ctx: ?*c.SSL_CTX = null,
    host: []const u8 = "",
    phase: ConnPhase = .connecting,
    // P0-1: 8KB → 32KB：8 流并发时每条流 HEADERS+DATA ≈ 2.2KB，8 条 ≈ 17KB + preface 33B + SETTINGS 15B，32KB 留充足余量
    send_buf: [32768]u8 = undefined,
    send_len: usize = 0,
    send_pos: usize = 0,
    // P0-1: 16KB → 32KB：与 send_buf 对称，避免大响应 trailer 块溢出
    recv_buf: [32768]u8 = undefined,
    recv_len: usize = 0,
    next_stream_id: u32 = 1,
    // P2-10: 多流并发——同时跟踪多条在途流
    max_concurrent_streams: u32 = 1,
    open_sids: [8]u32 = [_]u32{0} ** 8,
    stream_start_ns: [8]u64 = [_]u64{0} ** 8,
    stream_failed: [8]bool = [_]bool{false} ** 8,
    stream_req_sent: [8]bool = [_]bool{false} ** 8,
    // P2-9: 流类型跟踪
    stream_rpc_type: [8]RpcType = [_]RpcType{.unary} ** 8,
    last_status: u16 = 200,
    // 保留向后兼容（单流模式）
    open_sid: u32 = 0,
    stream_start_ns_legacy: u64 = 0,
    stream_is_failed: bool = false,
    req_sent: bool = false,
    // 指数退避重连
    reconnect_attempts: u32 = 0,
    next_retry_ns: u64 = 0,
    // 超时检测
    last_activity_ns: u64 = 0,
    // 限速令牌桶状态
    last_token_ns: u64 = 0,
    token_accum: f64 = 0.0,
};

/// 在途 HEADERS+DATA 帧对（每条流复用同一封包体）
const RequestFrames = struct {
    headers_block: [2048]u8 = undefined,
    headers_len: usize = 0,
    framed_msg: [4096]u8 = undefined,
    framed_len: usize = 0,
};

/// 组装并排队一条 RPC 的 HEADERS + DATA 帧
/// P2-10: 多流并发——分配一个新流槽位
/// P2-9: 支持 server-streaming 和 client-streaming
fn queueRpc(conn: *GrpcConn, rf: *const RequestFrames) bool {
    if (conn.next_stream_id > 0x7FFFFFF0) {
        conn.phase = .dead; // 流号耗尽：交给重连逻辑
        return false;
    }
    // P2-10: 检查是否有空闲流槽位
    var slot: ?usize = null;
    for (0..conn.max_concurrent_streams) |i| {
        if (conn.open_sids[i] == 0) {
            slot = i;
            break;
        }
    }
    if (slot == null) return false; // 所有流槽位都在途

    const sid = conn.next_stream_id;
    conn.next_stream_id += 2;
    const s = slot.?;

    // P2-9: 默认 unary（END_STREAM 在 DATA 帧上）
    // server_streaming 与 unary 客户端行为相同（单请求多响应）
    // client_streaming: 客户端发多帧，最后一帧才 END_STREAM
    const rpc_type: RpcType = .unary; // 基准测试默认一元

    var pos: usize = conn.send_len;
    // P2-9: client_streaming 需要两帧 DATA（中间帧不带 END_STREAM）
    const total_needed = if (rpc_type == .client_streaming)
        9 + rf.headers_len + 9 + rf.framed_len + 9 + rf.framed_len
    else
        9 + rf.headers_len + 9 + rf.framed_len;
    if (pos + total_needed > conn.send_buf.len) return false;

    // HEADERS: END_HEADERS（不带 END_STREAM，随后 DATA 结束流）
    writeH2Header(conn.send_buf[pos..][0..9], @intCast(rf.headers_len), FRAME_HEADERS, FLAG_END_HEADERS, sid);
    pos += 9;
    @memcpy(conn.send_buf[pos .. pos + rf.headers_len], rf.headers_block[0..rf.headers_len]);
    pos += rf.headers_len;

    if (rpc_type == .client_streaming) {
        // P2-9: 第一帧 DATA 不带 END_STREAM
        writeH2Header(conn.send_buf[pos..][0..9], @intCast(rf.framed_len), FRAME_DATA, 0, sid);
        pos += 9;
        @memcpy(conn.send_buf[pos .. pos + rf.framed_len], rf.framed_msg[0..rf.framed_len]);
        pos += rf.framed_len;
        // 第二帧 DATA 带 END_STREAM
        writeH2Header(conn.send_buf[pos..][0..9], @intCast(rf.framed_len), FRAME_DATA, FLAG_END_STREAM, sid);
        pos += 9;
        @memcpy(conn.send_buf[pos .. pos + rf.framed_len], rf.framed_msg[0..rf.framed_len]);
        pos += rf.framed_len;
    } else {
        // unary / server_streaming: DATA 带 END_STREAM
        writeH2Header(conn.send_buf[pos..][0..9], @intCast(rf.framed_len), FRAME_DATA, FLAG_END_STREAM, sid);
        pos += 9;
        @memcpy(conn.send_buf[pos .. pos + rf.framed_len], rf.framed_msg[0..rf.framed_len]);
        pos += rf.framed_len;
    }

    conn.send_len = pos;
    conn.open_sids[s] = sid;
    conn.stream_start_ns[s] = time.nanoTimestamp();
    conn.stream_failed[s] = false;
    conn.stream_req_sent[s] = false;
    conn.stream_rpc_type[s] = rpc_type;
    // 向后兼容
    conn.open_sid = sid;
    conn.stream_start_ns_legacy = conn.stream_start_ns[s];
    conn.stream_is_failed = false;
    conn.req_sent = false;
    conn.last_status = 200;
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
    // P2-10: 检查所有在途流的 req_sent 状态
    for (0..conn.max_concurrent_streams) |i| {
        if (conn.open_sids[i] > 0 and !conn.stream_req_sent[i] and conn.send_pos >= conn.send_len) {
            conn.stream_req_sent[i] = true;
            metrics.requests_sent += 1;
        }
    }
    // 向后兼容
    if (!conn.req_sent and conn.send_pos >= conn.send_len and conn.open_sid > 0) {
        conn.req_sent = true;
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

/// 令牌桶限速检查：返回 true 表示获得令牌可发送
fn tryAcquireToken(conn: *GrpcConn, rate_per_conn: f64) bool {
    if (rate_per_conn <= 0.0) return true;
    const now = time.nanoTimestamp();
    if (conn.last_token_ns == 0) conn.last_token_ns = now;
    const elapsed_s = @as(f64, @floatFromInt(now - conn.last_token_ns)) / 1_000_000_000.0;
    conn.token_accum += elapsed_s * rate_per_conn;
    if (conn.token_accum > rate_per_conn) conn.token_accum = rate_per_conn;
    conn.last_token_ns = now;
    if (conn.token_accum >= 1.0) {
        conn.token_accum -= 1.0;
        return true;
    }
    return false;
}

pub fn runGrpcEngine(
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
    // P2-10: 多流并发——从 cfg.streams 读取每连接最大并发流数（上限 8 个槽位）
    const max_streams: u32 = @min(@as(u32, @intCast(cfg.streams)), 8);
    for (conns) |*conn| {
        conn.* = .{};
        conn.max_concurrent_streams = if (max_streams > 0) max_streams else 1;
    }
    defer for (conns) |*conn| closeGrpcConn(conn);

    const tip = if (cfg.target_ip.len > 0) cfg.target_ip else cfg.url.host;
    const parsed = address.parseIpLiteral(tip, cfg.url.port) orelse return error.InvalidTargetIp;

    for (conns, 0..) |*conn, idx| {
        if (stop_flag.load(.acquire)) return;
        try openGrpcConn(conn, cfg, parsed, ssl_ctx, epoll_fd, @intCast(idx));
    }

    // 限速配置：per-connection 令牌桶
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
            const cidx: usize = @intCast(ev.data.u64);
            const conn = &conns[cidx];
            conn.last_activity_ns = now;

            if ((ev.events & (c.EPOLLERR | c.EPOLLHUP)) != 0) {
                metrics.errors_connect += 1;
                reconnectGrpc(conn, cfg, parsed, ssl_ctx, epoll_fd, @intCast(cidx));
                continue;
            }

            if ((ev.events & c.EPOLLOUT) != 0) {
                if (conn.phase == .connecting) {
                    var sock_err: c_int = 0;
                    var err_len: c.socklen_t = @sizeOf(c_int);
                    if (c.getsockopt(conn.fd, c.SOL_SOCKET, c.SO_ERROR, &sock_err, &err_len) < 0 or sock_err != 0) {
                        metrics.errors_connect += 1;
                        reconnectGrpc(conn, cfg, parsed, ssl_ctx, epoll_fd, @intCast(cidx));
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
                    // P0-2: 批量排队——一次 EPOLLOUT 尽量排满所有空闲流槽位，减少 per-RPC send 系统调用
                    var queued_any = false;
                    while (conn.send_len < conn.send_buf.len / 2) {
                        if (!tryAcquireToken(conn, rate_per_conn)) break;
                        if (!queueRpc(conn, &rf)) break;
                        queued_any = true;
                    }
                    if (queued_any) {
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

        // 周期性维护（~10Hz）：退避到期重连 + 超时检测 + 限速驱动
        if (now - last_maintain_ns >= 100_000_000) {
            last_maintain_ns = now;
            for (conns, 0..) |*conn, idx| {
                maintainGrpc(conn, cfg, parsed, ssl_ctx, epoll_fd, @intCast(idx), metrics, now, rate_per_conn, &rf);
            }
        }
    }
}

/// 周期性维护：退避到期重连 + 超时检测 + 限速下主动驱动发送
fn maintainGrpc(
    conn: *GrpcConn,
    cfg: cli.Config,
    parsed: address.SockAddr,
    ssl_ctx: ?*c.SSL_CTX,
    epoll_fd: c_int,
    idx: u64,
    metrics: *metrics_mod.WorkerMetrics,
    now: u64,
    rate_per_conn: f64,
    rf: *const RequestFrames,
) void {
    // 退避到期：尝试重连
    if (conn.phase == .backoff) {
        if (now >= conn.next_retry_ns) {
            openGrpcConn(conn, cfg, parsed, ssl_ctx, epoll_fd, idx) catch { swallowed.note(.grpc_connect); };
        }
        return;
    }

    // 超时检测
    if (conn.phase == .connecting or conn.phase == .handshaking_tls or
        conn.phase == .preface or conn.phase == .ready or conn.phase == .awaiting)
    {
        if (conn.last_activity_ns != 0 and now - conn.last_activity_ns > DEFAULT_TIMEOUT_NS) {
            metrics.errors_timeout += 1;
            reconnectGrpc(conn, cfg, parsed, ssl_ctx, epoll_fd, idx);
            return;
        }
    }

    // P0-2: 限速下：如果有令牌可用且在 ready 状态，批量排队多个 RPC
    if (rate_per_conn > 0.0 and conn.phase == .ready) {
        var queued_any = false;
        while (conn.send_len < conn.send_buf.len / 2) {
            if (!tryAcquireToken(conn, rate_per_conn)) break;
            if (!queueRpc(conn, rf)) break;
            queued_any = true;
        }
        if (queued_any) {
            conn.phase = .awaiting;
            flushSend(conn);
            checkGrpcReqSent(conn, metrics);
        }
    }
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
            reconnectGrpc(conn, cfg, parsed, ssl_ctx, epoll_fd, cidx);
        },
    }
}

fn openGrpcConn(conn: *GrpcConn, cfg: cli.Config, parsed: address.SockAddr, ssl_ctx: ?*c.SSL_CTX, epoll_fd: c_int, idx: u64) !void {
    // 退避门：dead 状态视为重连，需先过退避
    if (conn.phase == .dead or conn.phase == .backoff) {
        conn.reconnect_attempts += 1;
        conn.next_retry_ns = time.nanoTimestamp() + conn_fsm.backoffDelayNs(conn.reconnect_attempts);
        if (time.nanoTimestamp() < conn.next_retry_ns) {
            conn.phase = .backoff;
            return;
        }
    }

    const fd = c.socket(parsed.sa.ss_family, c.SOCK_STREAM | c.SOCK_NONBLOCK, 0);
    if (fd < 0) return error.SocketCreationFailed;
    const saved_attempts = conn.reconnect_attempts;
    conn.* = .{
        .fd = fd,
        .ssl_ctx = ssl_ctx,
        .host = cfg.url.host,
        .phase = .connecting,
        .last_activity_ns = time.nanoTimestamp(),
        .reconnect_attempts = saved_attempts,
    };

    const one: c_int = 1;
    _ = c.setsockopt(fd, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));
    // P3-14: TCP Fast Open——设置 TCP_FASTOPEN_CONNECT 让内核在 SYN 中携带数据
    if (cfg.tcp_fast_open) {
        _ = c.setsockopt(fd, c.IPPROTO_TCP, 29, &one, @sizeOf(c_int)); // TCP_FASTOPEN_CONNECT=29
    }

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

/// 关闭连接并安排指数退避重连
fn reconnectGrpc(conn: *GrpcConn, cfg: cli.Config, parsed: address.SockAddr, ssl_ctx: ?*c.SSL_CTX, epoll_fd: c_int, idx: u64) void {
    closeGrpcConn(conn);
    // 尝试立即重连（openGrpcConn 内部有退避门）
    openGrpcConn(conn, cfg, parsed, ssl_ctx, epoll_fd, idx) catch { swallowed.note(.grpc_connect); };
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
        } else if ((ftype == FRAME_HEADERS or ftype == FRAME_DATA) and sid > 0) {
            // P2-10: 多流并发——查找匹配的流槽位
            var found_slot: ?usize = null;
            for (0..conn.max_concurrent_streams) |i| {
                if (conn.open_sids[i] == sid) {
                    found_slot = i;
                    break;
                }
            }
            if (found_slot) |s| {
                if (ftype == FRAME_HEADERS) {
                    const st = hpack.Hpack.parseStatus(payload);
                    if (st != 0) {
                        conn.last_status = st;
                        if (st >= 400) conn.stream_failed[s] = true;
                    }
                    // P2-9: server-streaming 的 trailer HEADERS 可能包含 grpc-status
                    if (extractGrpcStatus(payload)) |gs| {
                        if (gs != 0) conn.stream_failed[s] = true;
                    }
                }
                if ((flags & FLAG_END_STREAM) != 0) {
                    // P2-9: END_STREAM 到达——无论 unary 还是 server-streaming，
                    // 都表示 RPC 完成（server-streaming 可能收到多个 DATA 帧后才到 END_STREAM）
                    const t_now = time.nanoTimestamp();
                    const rtt_ns = if (conn.stream_start_ns[s] > 0 and t_now >= conn.stream_start_ns[s]) t_now - conn.stream_start_ns[s] else 1000;
                    if (conn.stream_failed[s]) {
                        metrics.recordFailureAt(rtt_ns, t_now);
                    } else {
                        metrics.recordCompletion(conn.last_status, rtt_ns);
                    }
                    conn.open_sids[s] = 0; // 释放流槽位
                    // 检查是否所有流都完成了
                    var all_done = true;
                    for (0..conn.max_concurrent_streams) |j| {
                        if (conn.open_sids[j] != 0) {
                            all_done = false;
                            break;
                        }
                    }
                    if (all_done) {
                        conn.phase = .ready;
                        conn.reconnect_attempts = 0;
                    }
                    // 向后兼容
                    conn.open_sid = 0;
                }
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

test "grpc: gRPC h2 frame header encode roundtrip" {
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

test "grpc: gRPC trailer grpc-status best-effort extraction" {
    // 模拟 HPACK 字面量 trailer 块中出现的 grpc-status: 5
    const block = "\x00\x0b" ++ "grpc-status" ++ "\x01" ++ "5";
    try std.testing.expectEqual(@as(?u32, 5), extractGrpcStatus(block));
    try std.testing.expectEqual(@as(?u32, null), extractGrpcStatus("nothing-here"));
}

test "grpc: gRPC backoff delay matches conn_fsm formula" {
    // 确保 gRPC 退避公式与 conn_fsm 一致
    try std.testing.expectEqual(conn_fsm.backoffDelayNs(0), @as(u64, 100_000_000));
    try std.testing.expectEqual(conn_fsm.backoffDelayNs(1), @as(u64, 200_000_000));
    try std.testing.expectEqual(conn_fsm.backoffDelayNs(6), @as(u64, 5_000_000_000));
}

test "grpc: gRPC token bucket rate limiting" {
    var conn = GrpcConn{};
    // 无限速（rate=0）时永远返回 true
    try std.testing.expect(tryAcquireToken(&conn, 0.0));
    // 有限速时，首次应该返回 true（积累了一定时间的令牌）
    conn.last_token_ns = 0;
    conn.token_accum = 0.0;
    // rate=1000/s, 2ms 过去 → 积累 2 个令牌
    conn.last_token_ns = time.nanoTimestamp();
    time.sleepNs(2_000_000); // 2ms
    try std.testing.expect(tryAcquireToken(&conn, 1000.0)); // 消费第 1 个
    try std.testing.expect(tryAcquireToken(&conn, 1000.0)); // 消费第 2 个
    // 刚扣除完且时间未流逝（无新令牌），第 3 次应该返回 false
    try std.testing.expect(!tryAcquireToken(&conn, 1000.0));
}
