const std = @import("std");
pub const metrics = @import("../stats/metrics.zig");
pub const cli = @import("../cli.zig");
pub const time = @import("../stats/time.zig");
pub const hpack = @import("../proto/hpack.zig");
pub const http1 = @import("http1.zig");
pub const address = @import("../proto/address.zig");

pub const c = http1.c;

// 拆分后的子模块（engine/http2/）：本文件保留连接生命周期与事件泵。
pub const slots = @import("http2/slots.zig");
pub const flow = @import("http2/flow.zig");
pub const request = @import("http2/request.zig");
pub const frames = @import("http2/frames.zig");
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

pub const Http2Conn = struct {
    id: usize,
    fd: c_int = -1,
    ssl: ?*c.SSL = null,
    ssl_ctx: ?*c.SSL_CTX = null,
    state: Http2State = .idle,

    target_addr: c.sockaddr_storage,
    target_addr_len: c.socklen_t,
    bind_ip: ?[]const u8 = null,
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

    recv_buf: [32768]u8 = undefined,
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
        };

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
    }

    pub fn startConnect(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        self.metrics_ptr = m;
        // 重连退避门
        if (self.state == .closed) {
            self.reconnect_attempts += 1;
            const now = time.nanoTimestamp();
            const shift: u6 = @intCast(@min(self.reconnect_attempts, @as(u32, 6)));
            self.next_retry_ns = now + @min(@as(u64, 100_000_000) << shift, 5_000_000_000);
            if (now < self.next_retry_ns) {
                self.state = .backoff;
                return;
            }
        }
        if (self.awaiting_rate) {
            self.awaiting_rate = false;
            m.awaiting_rate_count -= 1;
        }
        self.cleanup(epoll_fd);

        const sock = c.socket(self.target_addr.ss_family, c.SOCK_STREAM | c.SOCK_NONBLOCK, 0);
        if (sock < 0) {
            m.recordConnectErrorAt(time.nanoTimestamp());
            self.scheduleReconnect(epoll_fd);
            return;
        }
        self.fd = sock;

        const one: c_int = 1;
        _ = c.setsockopt(self.fd, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));
        _ = c.setsockopt(self.fd, c.SOL_SOCKET, c.SO_REUSEADDR, &one, @sizeOf(c_int));
        const buf_size: c_int = 2 * 1024 * 1024;
        _ = c.setsockopt(self.fd, c.SOL_SOCKET, c.SO_RCVBUF, &buf_size, @sizeOf(c_int));
        _ = c.setsockopt(self.fd, c.SOL_SOCKET, c.SO_SNDBUF, &buf_size, @sizeOf(c_int));

        if (self.bind_ip) |bip| {
            // IP_BIND_ADDRESS_NO_PORT (Linux 4.2+): 延迟本地短暂端口分配至 connect()，防止单 IP 高并发端口耗尽（仅 IPv4 语义）
            if (self.target_addr.ss_family == c.AF_INET) {
                _ = c.setsockopt(self.fd, c.IPPROTO_IP, 24, &one, @sizeOf(c_int));
            }
            if (address.parseBindLiteral(bip)) |b| {
                if (b.sa.ss_family == self.target_addr.ss_family) {
                    _ = c.bind(self.fd, @ptrCast(&b.sa), b.len);
                }
            }
        }

        self.hs_start_ns = time.nanoTimestamp();
        self.hs_done = false;
        self.last_activity_ns = self.hs_start_ns;

        const res = c.connect(self.fd, @ptrCast(&self.target_addr), self.target_addr_len);
        if (res == 0) {
            try self.onTcpConnected(epoll_fd, m);
        } else {
            const err = std.c._errno().*;
            if (err == c.EINPROGRESS) {
                self.state = .connecting_tcp;
                var ev = c.epoll_event{
                    .events = c.EPOLLOUT | c.EPOLLERR | c.EPOLLHUP | c.EPOLLET,
                    .data = .{ .u64 = @as(u64, @intCast(self.id)) },
                };
                if (c.epoll_ctl(epoll_fd, c.EPOLL_CTL_ADD, self.fd, &ev) < 0) {
                    m.recordConnectErrorAt(time.nanoTimestamp());
                    self.scheduleReconnect(epoll_fd);
                    return;
                }
            } else {
                m.recordConnectErrorAt(time.nanoTimestamp());
                self.scheduleReconnect(epoll_fd);
            }
        }
    }

    fn scheduleReconnect(self: *Http2Conn, epoll_fd: c_int) void {
        self.cleanup(epoll_fd);
        self.reconnect_attempts += 1;
        const now = time.nanoTimestamp();
        const shift: u6 = @intCast(@min(self.reconnect_attempts, @as(u32, 6)));
        self.next_retry_ns = now + @min(@as(u64, 100_000_000) << shift, 5_000_000_000);
        self.state = .backoff;
    }

    pub fn maintain(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics, now: u64, timeout_ns: u64) void {
        self.metrics_ptr = m;
        switch (self.state) {
            .backoff => {
                if (now >= self.next_retry_ns) {
                    self.startConnect(epoll_fd, m) catch {};
                }
            },
            .connecting_tcp, .tls_handshaking, .sending_preface, .active => {
                const expecting = self.state == .active and self.active_stream_count > 0;
                const handshake = self.state == .connecting_tcp or
                    self.state == .tls_handshaking or self.state == .sending_preface;
                if ((expecting or handshake) and self.last_activity_ns != 0 and
                    now - self.last_activity_ns > timeout_ns)
                {
                    m.recordTimeoutErrorAt(time.nanoTimestamp());
                    self.scheduleReconnect(epoll_fd);
                }
            },
            else => {},
        }
    }

    pub fn onTcpConnected(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        if (self.ssl_ctx) |ctx| {
            if (self.ssl == null) {
                self.ssl = c.SSL_new(ctx);
                _ = c.SSL_set_fd(self.ssl, self.fd);

                // ALPN 协商 h2: 0x02, 'h', '2'
                const alpn_h2 = "\x02h2";
                _ = c.SSL_set_alpn_protos(self.ssl, alpn_h2, alpn_h2.len);
                _ = c.SSL_set_connect_state(self.ssl);
                // SNI（虚拟主机/CDN 必需；IP 时服务端忽略）
                if (self.host.len > 0) {
                    const host_c = std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}", .{self.host}, 0) catch null;
                    if (host_c) |h| {
                        _ = c.SSL_set_tlsext_host_name(self.ssl, h.ptr);
                        std.heap.c_allocator.free(h);
                    }
                }
            }

            self.state = .tls_handshaking;
            _ = try self.driveTlsHandshake(epoll_fd, m);
        } else {
            // 明文 HTTP/2 (Prior Knowledge, RFC 7540 §3.4 / RFC 9113 §3.4)
            if (!self.hs_done) {
                self.hs_done = true;
                self.reconnect_attempts = 0;
                const now = time.nanoTimestamp();
                m.recordHandshakeAt(now - self.hs_start_ns, now);
            }
            try self.onTlsDone(epoll_fd, m);
        }
    }

    fn driveTlsHandshake(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        const ret = c.SSL_do_handshake(self.ssl);
        if (ret == 1) {
            if (!self.hs_done) {
                self.hs_done = true;
                self.reconnect_attempts = 0;
                const now = time.nanoTimestamp();
                m.recordHandshakeAt(now - self.hs_start_ns, now);
            }
            try self.onTlsDone(epoll_fd, m);
            return true;
        }

        const err = c.SSL_get_error(self.ssl, ret);
        if (err == c.SSL_ERROR_WANT_READ or err == c.SSL_ERROR_WANT_WRITE) {
            const ev_mask: u32 = if (err == c.SSL_ERROR_WANT_READ) (c.EPOLLIN | c.EPOLLET) else (c.EPOLLOUT | c.EPOLLET);
            var ev = c.epoll_event{
                .events = ev_mask | c.EPOLLERR | c.EPOLLHUP,
                .data = .{ .u64 = @as(u64, @intCast(self.id)) },
            };
            _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_MOD, self.fd, &ev);
            return false;
        } else {
            m.recordConnectErrorAt(time.nanoTimestamp());
            self.cleanup(epoll_fd);
            try self.startConnect(epoll_fd, m);
            return false;
        }
    }

    fn onTlsDone(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) !void {
        // 组装 HTTP/2 Preface + SETTINGS Frame
        // Client Preface (24B): "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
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
                        self.cleanup(epoll_fd);
                        try self.startConnect(epoll_fd, m);
                        return;
                    }

                    // 7. 若 Stream ID 耗尽且在途流已排空，优雅重连 (RFC 7540 §5.1.1)
                    if (self.next_stream_id >= 0x7FFF_FF00 and self.active_stream_count == 0) {
                        self.cleanup(epoll_fd);
                        try self.startConnect(epoll_fd, m);
                        return;
                    }

                    if (!flushed or !read_active or !flushed2) {
                        // 注册 epoll 事件驱动
                        var ev_mask: u32 = c.EPOLLIN | c.EPOLLERR | c.EPOLLHUP | c.EPOLLET;
                        if (self.send_pos < self.send_len) {
                            ev_mask |= c.EPOLLOUT;
                        }
                        var ev = c.epoll_event{
                            .events = ev_mask,
                            .data = .{ .u64 = @as(u64, @intCast(self.id)) },
                        };
                        _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_MOD, self.fd, &ev);
                        return;
                    }
                },
                .connecting_tcp, .tls_handshaking, .idle, .backoff, .closed => return,
            }
        }
    }

    fn driveRead(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        while (true) {
            if (self.recv_len >= self.recv_buf.len) {
                // 帧不超过服务端 MAX_FRAME_SIZE(≤16777215) 但缓冲仅 32KB；
                // 满缓冲说明存在残缺超长帧或解析缺陷，fail-closed 重连而非静默丢数据
                m.recordReadWriteErrorAt(time.nanoTimestamp());
                self.cleanup(epoll_fd);
                try self.startConnect(epoll_fd, m);
                return false;
            }
            const space = self.recv_buf.len - self.recv_len;
            const ptr = self.recv_buf[self.recv_len..].ptr;

            const r: isize = if (self.ssl) |s|
                c.SSL_read(s, ptr, @intCast(space))
            else
                c.read(self.fd, ptr, space);

            if (r <= 0) {
                if (self.ssl) |s| {
                    const err = c.SSL_get_error(s, @intCast(r));
                    if (err == c.SSL_ERROR_WANT_READ) return false;
                } else {
                    const err = std.c._errno().*;
                    if (err == c.EAGAIN or err == c.EWOULDBLOCK) return false;
                }
                self.cleanup(epoll_fd);
                try self.startConnect(epoll_fd, m);
                return false;
            }

            self.recv_len += @intCast(r);
            m.recordBytesReceivedAt(@intCast(r), time.nanoTimestamp());

            // 解析接收缓冲区中的完整 HTTP/2 帧
            try frames.processFrames(self, epoll_fd, m);
        }
    }

    /// 空闲时由 Worker 调用，retry 因限速挂起的流填充
    pub fn tick(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) void {
        if (self.awaiting_rate and self.state == .active) {
            self.driveLoop(epoll_fd, m) catch {};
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
            self.cleanup(epoll_fd);
            try self.startConnect(epoll_fd, m);
            return;
        }

        switch (self.state) {
            .connecting_tcp => {
                var err: c_int = 0;
                var len: c.socklen_t = @sizeOf(c_int);
                if (c.getsockopt(self.fd, c.SOL_SOCKET, c.SO_ERROR, &err, &len) < 0 or err != 0) {
                    m.recordConnectErrorAt(time.nanoTimestamp());
                    self.cleanup(epoll_fd);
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
    }
};
