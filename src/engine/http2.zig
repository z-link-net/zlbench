//! HTTP/2 压测引擎：连接生命周期、帧泵与流控。
const std = @import("std");
pub const metrics = @import("../stats/metrics.zig");
pub const cli = @import("../cli.zig");
pub const time = @import("../stats/time.zig");
pub const hpack = @import("../proto/hpack.zig");
pub const http1 = @import("http1.zig");
pub const address = @import("../proto/address.zig");
const conn_fsm = @import("conn_fsm.zig");

pub const c = http1.c;

// 拆分后的子模块（engine/http2/）：本文件保留连接生命周期与事件泵。
pub const slots = @import("http2/slots.zig");
pub const flow = @import("http2/flow.zig");
pub const request = @import("http2/request.zig");
pub const frames = @import("http2/frames.zig");
const h2_diag = @import("http2/diag.zig");
const swallowed = @import("../swallowed.zig");
// 再导出：保持 engine/http2.zig 对外符号不变（StreamSlot/canOpenStream 原本即 pub）。
pub const StreamSlot = slots.StreamSlot;
pub const canOpenStream = slots.canOpenStream;
// prepareRequestSlotAt 原本为私有，保持门面可见性不放宽。
const prepareRequestSlotAt = slots.prepareRequestSlotAt;

pub const Http2State = enum {
    idle,
    connecting_tcp,
    tls_handshaking,
    sending_preface,
    active,
    backoff,
    closed,
};

pub const CleanupReason = enum {
    unspecified,
    connect_restart,
    reconnect_backoff,
    timeout,
    tls_handshake,
    goaway,
    stream_id_exhausted,
    receive_buffer_full,
    read_error,
    socket_event,
    connect_error,
    write_error,
    worker_shutdown,

    pub fn label(self: CleanupReason) []const u8 {
        return switch (self) {
            .unspecified => "unspecified",
            .connect_restart => "connect_restart",
            .reconnect_backoff => "reconnect_backoff",
            .timeout => "timeout",
            .tls_handshake => "tls_handshake",
            .goaway => "goaway",
            .stream_id_exhausted => "stream_id_exhausted",
            .receive_buffer_full => "receive_buffer_full",
            .read_error => "read_error",
            .socket_event => "socket_event",
            .connect_error => "connect_error",
            .write_error => "write_error",
            .worker_shutdown => "worker_shutdown",
        };
    }
};

pub const CompletionSource = enum { rst_stream, headers, continuation, data };

pub const Http2Conn = struct {
    id: usize,
    fd: c_int = -1,
    ssl: ?*c.SSL = null,
    ssl_ctx: ?*c.SSL_CTX = null,
    state: Http2State = .idle,

    target_addr: c.sockaddr_storage,
    target_addr_len: c.socklen_t,
    bind_ip: ?[]const u8 = null,
    /// 内核 socket 收发缓冲（0 = 协议默认）。由 worker 按 --sock-buf 注入。
    sock_buf_bytes: c_int = 0,
    host: []const u8,
    path: []const u8,

    // 多路复用配置
    max_streams: usize,
    next_stream_id: u32 = 1,
    active_stream_count: usize = 0,
    stream_slots: []StreamSlot,
    awaiting_rate: bool = false,

    // 缓冲区
    hpack_req_buf: [2048]u8 = undefined,
    hpack_req_len: usize = 0,
    data: ?[]const u8 = null,

    send_buf: [32768]u8 = undefined,
    send_len: usize = 0,
    send_pos: usize = 0,

    /// 帧接收缓冲：堆上按需增长（8KB 起 / 64KB 封顶），见 conn_fsm.growBuf。
    recv_buf: []u8 = &.{},
    recv_len: usize = 0,

    // HEADERS/CONTINUATION 跨帧拼接缓冲（RFC 7540 §6.10：同一连接同一时刻至多一个未完成头块）
    pending_hdr_buf: [16384]u8 = undefined,
    pending_hdr_len: usize = 0,
    pending_hdr_stream: u32 = 0,
    pending_hdr_end_stream: bool = false,

    // 连接级 flow control 已消费未回 WINDOW_UPDATE 的 DATA 字节
    conn_wu_pending: u64 = 0,
    // 发送侧 flow control（服务端声明的窗口）：连接级 / 每流 / MAX_FRAME_SIZE
    srv_conn_window: u64 = 65535,
    srv_initial_window_size: u64 = 65535,
    srv_max_frame_size: u32 = 16384,
    // 服务端 GOAWAY：停止新建流，等在途流完结后优雅重连
    goaway: bool = false,

    hs_start_ns: u64 = 0,
    hs_done: bool = false,
    allocator: std.mem.Allocator,
    // 连接级指数退避与超时检测
    reconnect_attempts: u32 = 0,
    next_retry_ns: u64 = 0,
    last_activity_ns: u64 = 0,
    metrics_ptr: ?*metrics.WorkerMetrics = null,
    diag_enabled: bool = false,
    diag_rst_codes: [15]u64 = [_]u64{0} ** 15,
    diag_rst_without_status: u64 = 0,
    diag_missing_status_headers: u64 = 0,
    diag_missing_status_continuation: u64 = 0,
    diag_missing_status_data: u64 = 0,
    diag_read_result: i64 = 0,
    diag_read_ssl_error: i32 = -1,
    diag_read_errno: i32 = 0,
    diag_read_ssl_error_code: u64 = 0,
    diag_read_ssl_error_text: [128]u8 = [_]u8{0} ** 128,

    pub fn init(
        allocator: std.mem.Allocator,
        id: usize,
        target_ip: []const u8,
        port: u16,
        bind_ip: ?[]const u8,
        ssl_ctx: ?*c.SSL_CTX,
        path: []const u8,
        host: []const u8,
        max_streams: usize,
        method: []const u8,
        headers: []const []const u8,
        data: ?[]const u8,
    ) !Http2Conn {
        // 双栈解析：IPv4/IPv6 字面量统一转 sockaddr_storage（fail-closed）
        const parsed = address.parseIpLiteral(target_ip, port) orelse return error.InvalidTargetIp;

        var conn = Http2Conn{
            .id = id,
            // address.zig 与本模块分属不同 @cImport 块，C struct 类型不互通：按真实长度做字节级拷贝
            .target_addr = blk: {
                var storage: c.sockaddr_storage = std.mem.zeroes(c.sockaddr_storage);
                const nbytes: usize = @intCast(parsed.len);
                @memcpy(std.mem.asBytes(&storage)[0..nbytes], std.mem.asBytes(&parsed.sa)[0..nbytes]);
                break :blk storage;
            },
            .target_addr_len = parsed.len,
            .bind_ip = bind_ip,
            .ssl_ctx = ssl_ctx,
            .host = host,
            .path = path,
            .max_streams = @max(1, max_streams),
            .stream_slots = try allocator.alloc(StreamSlot, @max(1, max_streams)),
            .allocator = allocator,
            .data = data,
            .diag_enabled = h2_diag.enabled(),
        };
        errdefer allocator.free(conn.stream_slots);

        conn.recv_buf = try allocator.alloc(u8, conn_fsm.recv_buf_initial);
        errdefer allocator.free(conn.recv_buf);

        for (conn.stream_slots) |*s| {
            s.* = .{};
        }

        // 预生成标准请求的 HPACK 头块 (兼容 TLS 与明文 h2c)
        const data_len = if (data) |d| d.len else 0;
        conn.hpack_req_len = try hpack.Hpack.encodeRequest(
            &conn.hpack_req_buf,
            method,
            host,
            path,
            ssl_ctx != null,
            headers,
            data_len,
        );

        return conn;
    }

    pub fn initDefault(
        allocator: std.mem.Allocator,
        id: usize,
        target_ip: []const u8,
        port: u16,
        bind_ip: ?[]const u8,
        ssl_ctx: ?*c.SSL_CTX,
        path: []const u8,
        host: []const u8,
        max_streams: usize,
    ) !Http2Conn {
        return init(allocator, id, target_ip, port, bind_ip, ssl_ctx, path, host, max_streams, "GET", &.{}, null);
    }

    pub fn deinit(self: *Http2Conn) void {
        self.allocator.free(self.stream_slots);
        if (self.recv_buf.len > 0) {
            self.allocator.free(self.recv_buf);
            self.recv_buf = &.{};
        }
    }

    pub fn startConnect(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        self.metrics_ptr = m;
        // 重连退避门
        if (conn_fsm.gateReconnect(self, time.nanoTimestamp())) return;
        if (self.awaiting_rate) {
            self.awaiting_rate = false;
            m.awaiting_rate_count -= 1;
        }
        self.cleanupWithReason(epoll_fd, .connect_restart);

        // 建链原语见 engine/conn_fsm.zig；H2 默认 1MB（原 2MB）：帧多但仍远低于
        // 单连接 2MB 上限，--sock-buf 可显式放大
        const sock = conn_fsm.openStreamSocket(self, 1024 * 1024);
        if (sock < 0) {
            m.recordConnectErrorAt(time.nanoTimestamp());
            self.scheduleReconnect(epoll_fd, .reconnect_backoff);
            return;
        }
        self.fd = sock;

        self.hs_start_ns = time.nanoTimestamp();
        self.hs_done = false;
        self.last_activity_ns = self.hs_start_ns;

        switch (conn_fsm.startTcpConnect(self, epoll_fd)) {
            .immediate => try self.onTcpConnected(epoll_fd, m),
            // 异步 connect：EPOLLOUT 兴趣已挂好，等事件回来再走 onTcpConnected
            .in_progress => {},
            .failed => {
                m.recordConnectErrorAt(time.nanoTimestamp());
                self.scheduleReconnect(epoll_fd, .reconnect_backoff);
            },
        }
    }

    fn scheduleReconnect(self: *Http2Conn, epoll_fd: c_int, reason: CleanupReason) void {
        self.cleanupWithReason(epoll_fd, reason);
        conn_fsm.armBackoff(self, time.nanoTimestamp());
    }

    pub fn maintain(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics, now: u64, timeout_ns: u64) void {
        self.metrics_ptr = m;
        switch (self.state) {
            .backoff => {
                if (conn_fsm.backoffExpired(self, now)) {
                    self.startConnect(epoll_fd, m) catch { swallowed.note(.http_connect); };
                }
            },
            .connecting_tcp, .tls_handshaking, .sending_preface, .active => {
                const expecting = self.state == .active and self.active_stream_count > 0;
                const handshake = self.state == .connecting_tcp or
                    self.state == .tls_handshaking or self.state == .sending_preface;
                if ((expecting or handshake) and conn_fsm.isIdleTimeout(self, now, timeout_ns)) {
                    m.recordTimeoutErrorAt(time.nanoTimestamp());
                    self.scheduleReconnect(epoll_fd, .timeout);
                }
            },
            else => {},
        }
    }

    pub fn onTcpConnected(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        if (self.ssl_ctx) |ctx| {
            if (self.ssl == null) {
                // ALPN 协商 h2: 0x02, 'h', '2'
                conn_fsm.setupClientSsl(self, ctx, "\x02h2");
            }
            self.state = .tls_handshaking;
            _ = try self.driveTlsHandshake(epoll_fd, m);
        } else {
            // 明文 HTTP/2 (Prior Knowledge, RFC 7540 §3.4 / RFC 9113 §3.4)
            conn_fsm.noteHandshakeDone(self, m, time.nanoTimestamp());
            try self.onTlsDone(epoll_fd, m);
        }
    }

    fn driveTlsHandshake(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        switch (conn_fsm.stepTlsHandshake(self)) {
            .done => {
                conn_fsm.noteHandshakeDone(self, m, time.nanoTimestamp());
                // 握手期 armTlsInterest 只挂了单侧，这里恢复常驻读写兴趣
                conn_fsm.armResident(self, epoll_fd, c.EPOLL_CTL_MOD);
                try self.onTlsDone(epoll_fd, m);
                return true;
            },
            .want_read, .want_write => |want| {
                conn_fsm.armTlsInterest(self, epoll_fd, want);
                return false;
            },
            .fatal => {
                m.recordConnectErrorAt(time.nanoTimestamp());
                self.cleanupWithReason(epoll_fd, .tls_handshake);
                try self.startConnect(epoll_fd, m);
                return false;
            },
        }
    }

    fn onTlsDone(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) !void {
        // 组装 HTTP/2 Preface + SETTINGS Frame
        // 客户端 Preface（24B）："PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
        const preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
        @memcpy(self.send_buf[0..preface.len], preface);
        var offset: usize = preface.len;

        // SETTINGS 帧 (9B Header + 6B payload: ENABLE_PUSH=0)
        // Length=6 (0x00, 0x00, 0x06), Type=4 (SETTINGS), Flags=0, StreamID=0
        const settings_frame = [_]u8{
            0x00, 0x00, 0x06, // Length: 6
            0x04, // Type: SETTINGS
            0x00, // Flags: 0
            0x00, 0x00, 0x00, 0x00, // Stream: 0
            0x00, 0x02, // SETTINGS_ENABLE_PUSH
            0x00, 0x00, 0x00, 0x00, // Value: 0
        };
        @memcpy(self.send_buf[offset .. offset + settings_frame.len], &settings_frame);
        offset += settings_frame.len;

        self.send_len = offset;
        self.send_pos = 0;
        self.state = .sending_preface;

        // 立即尝试发送 Preface 并填充第一批并发流
        try self.driveLoop(epoll_fd, m);
    }

    pub fn driveLoop(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        while (true) {
            switch (self.state) {
                .sending_preface => {
                    const flushed = try request.flushSend(self, epoll_fd, m);
                    if (!flushed) return;
                    // Preface 发送完成，切换至 active
                    self.state = .active;
                    request.fillStreams(self, m);
                },
                .active => {
                    // 1. 发送缓冲队列中的帧（HEADERS / SETTINGS ACK / WINDOW_UPDATE）
                    const flushed = try request.flushSend(self, epoll_fd, m);
                    // 2. 接收对端数据并处理 HTTP/2 帧（可能累计 WU pending）
                    const read_active = try self.driveRead(epoll_fd, m);
                    // driveRead 可能已重连/进入退避（fd 已关闭）：立即终止本轮后续操作
                    if (self.state != .active) return;
                    // 3. 尝试回扩 flow control 窗口（send_buf 可能刚腾出空间）
                    flow.trySendWindowUpdates(self);
                    // 4. 如果有流完结，补充新流
                    request.fillStreams(self, m);
                    if (self.state != .active) return;
                    // 5. 发送本轮新排队的 WU / HEADERS
                    const flushed2 = try request.flushSend(self, epoll_fd, m);

                    // 6. GOAWAY 后停止新建流；在途流排空则优雅重连
                    if (self.goaway and self.active_stream_count == 0) {
                        self.cleanupWithReason(epoll_fd, .goaway);
                        try self.startConnect(epoll_fd, m);
                        return;
                    }

                    // 7. 若 Stream ID 耗尽且在途流已排空，优雅重连 (RFC 7540 §5.1.1)
                    if (self.next_stream_id >= 0x7FFF_FF00 and self.active_stream_count == 0) {
                        self.cleanupWithReason(epoll_fd, .stream_id_exhausted);
                        try self.startConnect(epoll_fd, m);
                        return;
                    }

                    if (!flushed or !read_active or !flushed2) {
                        // 兴趣常驻（建链/握手完成时已按 EPOLLIN|EPOLLOUT|…  挂好，ET）：
                        // 写方向由可写边沿唤醒、读侧已读到 EAGAIN，这里只回到事件循环。
                        return;
                    }
                },
                .connecting_tcp, .tls_handshaking, .idle, .backoff, .closed => return,
            }
        }
    }

    fn driveRead(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        // 同一次事件突发共用取时
        const now = time.nanoTimestamp();
        while (true) {
            if (self.recv_len >= self.recv_buf.len) {
                // 缓冲满：先按需倍增（8KB→…→64KB）。到顶仍满说明存在残缺超长帧
                // 或解析缺陷，fail-closed 重连而非静默丢数据
                if (self.recv_buf.len < conn_fsm.recv_buf_cap) {
                    self.recv_buf = try conn_fsm.growBuf(self.allocator, self.recv_buf, conn_fsm.recv_buf_cap);
                } else {
                    m.recordReadWriteErrorAt(time.nanoTimestamp());
                    self.cleanupWithReason(epoll_fd, .receive_buffer_full);
                    try self.startConnect(epoll_fd, m);
                    return false;
                }
            }
            const space = self.recv_buf.len - self.recv_len;
            const ptr = self.recv_buf[self.recv_len..].ptr;

            const r: isize = if (self.ssl) |s|
                c.SSL_read(s, ptr, @intCast(space))
            else
                c.read(self.fd, ptr, space);

            if (r <= 0) {
                var ssl_error: c_int = -1;
                var read_errno: c_int = 0;
                if (self.ssl) |s| {
                    ssl_error = c.SSL_get_error(s, @intCast(r));
                    if (ssl_error == c.SSL_ERROR_WANT_READ) return false;
                    if (ssl_error == c.SSL_ERROR_SYSCALL) read_errno = std.c._errno().*;
                    if (self.diag_enabled and ssl_error == c.SSL_ERROR_SSL) {
                        const openssl_error = c.ERR_get_error();
                        self.diag_read_ssl_error_code = @intCast(openssl_error);
                        if (openssl_error != 0) {
                            c.ERR_error_string_n(openssl_error, self.diag_read_ssl_error_text[0..].ptr, self.diag_read_ssl_error_text.len);
                        }
                    }
                } else {
                    read_errno = std.c._errno().*;
                    if (read_errno == c.EAGAIN or read_errno == c.EWOULDBLOCK) return false;
                }
                if (self.diag_enabled) {
                    self.diag_read_result = r;
                    self.diag_read_ssl_error = ssl_error;
                    self.diag_read_errno = read_errno;
                }
                self.cleanupWithReason(epoll_fd, .read_error);
                try self.startConnect(epoll_fd, m);
                return false;
            }

            self.recv_len += @intCast(r);
            m.recordBytesReceivedAt(@intCast(r), now);

            // 解析接收缓冲区中的完整 HTTP/2 帧
            try frames.processFrames(self, epoll_fd, m);
        }
    }

    /// 空闲时由 Worker 调用，retry 因限速挂起的流填充
    pub fn tick(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) void {
        if (self.awaiting_rate and self.state == .active) {
            self.driveLoop(epoll_fd, m) catch { swallowed.note(.http_drive); };
        }
    }

    pub fn handleEvent(self: *Http2Conn, epoll_fd: c_int, events: u32, m: *metrics.WorkerMetrics) anyerror!void {
        self.metrics_ptr = m;
        self.last_activity_ns = time.nanoTimestamp();
        if ((events & (c.EPOLLERR | c.EPOLLHUP)) != 0) {
            if (self.state == .connecting_tcp) {
                m.recordConnectErrorAt(time.nanoTimestamp());
            } else if (slots.hasMeasuredInflight(self)) {
                // 空闲连接被服务端重置视为正常回收，不污染基准有效性
                m.recordReadWriteErrorAt(time.nanoTimestamp());
            }
            self.cleanupWithReason(epoll_fd, .socket_event);
            try self.startConnect(epoll_fd, m);
            return;
        }

        switch (self.state) {
            .connecting_tcp => {
                var err: c_int = 0;
                var len: c.socklen_t = @sizeOf(c_int);
                if (c.getsockopt(self.fd, c.SOL_SOCKET, c.SO_ERROR, &err, &len) < 0 or err != 0) {
                    m.recordConnectErrorAt(time.nanoTimestamp());
                    self.cleanupWithReason(epoll_fd, .connect_error);
                    try self.startConnect(epoll_fd, m);
                    return;
                }
                try self.onTcpConnected(epoll_fd, m);
            },
            .tls_handshaking => {
                _ = try self.driveTlsHandshake(epoll_fd, m);
            },
            .sending_preface, .active => {
                try self.driveLoop(epoll_fd, m);
            },
            .idle, .backoff, .closed => {},
        }
    }

    pub fn cleanup(self: *Http2Conn, epoll_fd: c_int) void {
        self.cleanupWithReason(epoll_fd, .unspecified);
    }

    pub fn cleanupWithReason(self: *Http2Conn, epoll_fd: c_int, reason: CleanupReason) void {
        var active_measured: u64 = 0;
        for (self.stream_slots) |*slot| {
            if (slot.active and slot.measured) active_measured += 1;
        }
        if (self.diag_enabled and (active_measured > 0 or self.hasDiagnostics())) {
            var code_buf: [128]u8 = undefined;
            var code_len: usize = 0;
            for (self.diag_rst_codes, 0..) |count, code| {
                if (count == 0) continue;
                const part = std.fmt.bufPrint(code_buf[code_len..], "{d}:{d},", .{ code, count }) catch break;
                code_len += part.len;
            }
            std.debug.print("H2_DIAG conn={d} fd={d} reason={s} active_cleanup={d} read_result={d} ssl_error={d} errno={d} ssl_error_code=0x{x} ssl_error_text={s} rst_without_status={d} missing_status_headers={d} missing_status_continuation={d} missing_status_data={d} rst_codes={s}\n", .{
                self.id,
                self.fd,
                reason.label(),
                active_measured,
                self.diag_read_result,
                self.diag_read_ssl_error,
                self.diag_read_errno,
                self.diag_read_ssl_error_code,
                std.mem.sliceTo(self.diag_read_ssl_error_text[0..], 0),
                self.diag_rst_without_status,
                self.diag_missing_status_headers,
                self.diag_missing_status_continuation,
                self.diag_missing_status_data,
                code_buf[0..code_len],
            });
        }
        if (self.metrics_ptr) |m| {
            const now = time.nanoTimestamp();
            for (self.stream_slots) |*slot| {
                if (slot.active and slot.measured) m.recordFailureAt(now - slot.start_ns, now);
            }
        }
        if (self.fd >= 0) {
            _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_DEL, self.fd, null);
            if (self.ssl) |s| {
                _ = c.SSL_shutdown(s);
                c.SSL_free(s);
                self.ssl = null;
            }
            _ = c.close(self.fd);
            self.fd = -1;
        }
        self.state = .closed;
        self.active_stream_count = 0;
        self.next_stream_id = 1;
        self.recv_len = 0;
        self.send_len = 0;
        self.send_pos = 0;
        self.pending_hdr_len = 0;
        self.pending_hdr_stream = 0;
        self.pending_hdr_end_stream = false;
        self.conn_wu_pending = 0;
        self.srv_conn_window = 65535;
        self.srv_initial_window_size = 65535;
        self.srv_max_frame_size = 16384;
        self.goaway = false;
        self.last_activity_ns = 0;
        for (self.stream_slots) |*slot| {
            slot.active = false;
            slot.measured = false;
            slot.last_status = 0;
            slot.wu_pending = 0;
            slot.win = 65535;
            slot.data_sent = 0;
        }
        @memset(self.diag_rst_codes[0..], 0);
        self.diag_rst_without_status = 0;
        self.diag_missing_status_headers = 0;
        self.diag_missing_status_continuation = 0;
        self.diag_missing_status_data = 0;
        self.diag_read_result = 0;
        self.diag_read_ssl_error = -1;
        self.diag_read_errno = 0;
        self.diag_read_ssl_error_code = 0;
        @memset(self.diag_read_ssl_error_text[0..], 0);
    }

    pub fn hasDiagnostics(self: *const Http2Conn) bool {
        if (self.diag_rst_without_status != 0 or self.diag_missing_status_headers != 0 or
            self.diag_missing_status_continuation != 0 or self.diag_missing_status_data != 0) return true;
        for (self.diag_rst_codes) |count| if (count != 0) return true;
        return false;
    }
};
