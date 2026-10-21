const std = @import("std");
pub const metrics = @import("../stats/metrics.zig");
pub const cli = @import("../cli.zig");
pub const time = @import("../stats/time.zig");
pub const hpack = @import("../proto/hpack.zig");
pub const http1 = @import("http1.zig");

pub const c = http1.c;

pub const Http2State = enum {
    idle,
    connecting_tcp,
    tls_handshaking,
    sending_preface,
    active,
    backoff,
    closed,
};

pub const StreamSlot = struct {
    stream_id: u32 = 0,
    start_ns: u64 = 0,
    sched_ns: u64 = 0,
    active: bool = false,
    last_status: u16 = 0,
    measured: bool = false,
    wu_pending: u64 = 0, // 该流已消费但尚未回 WINDOW_UPDATE 的 DATA 字节
};

fn prepareRequestSlotAt(slot: *StreamSlot, stream_id: u32, dispatch_ns: u64, sched_ns: u64, m: *metrics.WorkerMetrics) bool {
    if (m.measurement_end_ns != 0 and dispatch_ns >= m.measurement_end_ns) return false;
    slot.stream_id = stream_id;
    slot.start_ns = dispatch_ns;
    slot.sched_ns = sched_ns;
    slot.measured = m.isMeasurementOpenAt(dispatch_ns);
    slot.active = true;
    return true;
}

pub const Http2Conn = struct {
    id: usize,
    fd: c_int = -1,
    ssl: ?*c.SSL = null,
    ssl_ctx: ?*c.SSL_CTX = null,
    state: Http2State = .idle,

    target_addr: c.sockaddr_in,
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
        var addr: c.sockaddr_in = std.mem.zeroes(c.sockaddr_in);
        addr.sin_family = c.AF_INET;
        addr.sin_port = std.mem.nativeToBig(u16, port);
        const ip_c = try std.fmt.allocPrintSentinel(allocator, "{s}", .{target_ip}, 0);
        defer allocator.free(ip_c);
        if (c.inet_pton(c.AF_INET, ip_c.ptr, &addr.sin_addr) <= 0) {
            return error.InvalidTargetIp;
        }

        var conn = Http2Conn{
            .id = id,
            .target_addr = addr,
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

        const sock = c.socket(c.AF_INET, c.SOCK_STREAM | c.SOCK_NONBLOCK, 0);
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
            // IP_BIND_ADDRESS_NO_PORT (Linux 4.2+): 延迟本地短暂端口分配至 connect()，防止单 IP 高并发端口耗尽
            _ = c.setsockopt(self.fd, c.IPPROTO_IP, 24, &one, @sizeOf(c_int));

            var baddr: c.sockaddr_in = std.mem.zeroes(c.sockaddr_in);
            baddr.sin_family = c.AF_INET;
            baddr.sin_port = 0;
            const bip_c = try std.fmt.allocPrintSentinel(self.allocator, "{s}", .{bip}, 0);
            defer self.allocator.free(bip_c);
            _ = c.inet_pton(c.AF_INET, bip_c.ptr, &baddr.sin_addr);
            _ = c.bind(self.fd, @ptrCast(&baddr), @sizeOf(c.sockaddr_in));
        }

        self.hs_start_ns = time.nanoTimestamp();
        self.hs_done = false;
        self.last_activity_ns = self.hs_start_ns;

        const res = c.connect(self.fd, @ptrCast(&self.target_addr), @sizeOf(c.sockaddr_in));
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
            0x04,             // Type: SETTINGS
            0x00,             // Flags: 0
            0x00, 0x00, 0x00, 0x00, // Stream: 0
            0x00, 0x02,       // SETTINGS_ENABLE_PUSH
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

    /// 开启并发流填充管道
    fn fillStreams(self: *Http2Conn, m: *metrics.WorkerMetrics) void {
        for (self.stream_slots) |*slot| {
            if (!slot.active and self.active_stream_count < self.max_streams) {
                // Stream ID limit (RFC 7540 §5.1.1): client stream IDs cannot exceed 2^31 - 1
                if (self.next_stream_id >= 0x7FFF_FF00) break;
                const data_payload = self.data orelse &.{};
                const has_data = data_payload.len > 0;
                const needed_send = 9 + self.hpack_req_len + (if (has_data) (9 + data_payload.len) else 0);
                // Check queue capacity before consuming a request token.
                if (self.send_len + needed_send > self.send_buf.len) break;
                if (!m.tryAcquireRequest()) {
                    if (!self.awaiting_rate) {
                        self.awaiting_rate = true;
                        m.awaiting_rate_count += 1;
                    }
                    break;
                }
                if (self.awaiting_rate) {
                    self.awaiting_rate = false;
                    m.awaiting_rate_count -= 1;
                }
                // Stamp each request at its own dispatch boundary. A slow previous
                // slot must not give later slots a pre-cutoff timestamp.
                const dispatch_ns = time.nanoTimestamp();
                const sched_ns = m.last_acquired_sched_ns;
                const stream_id = self.next_stream_id;
                if (!prepareRequestSlotAt(slot, stream_id, dispatch_ns, sched_ns, m)) {
                    m.refundRequestTokens(1);
                    break;
                }
                self.next_stream_id += 2; // 客户端只分配奇数流

                self.active_stream_count += 1;
                if (slot.measured) m.requests_sent += 1;

                // 写入 HEADERS 帧
                // Length (24b)
                const payload_len = @as(u24, @intCast(self.hpack_req_len));
                self.send_buf[self.send_len + 0] = @intCast((payload_len >> 16) & 0xFF);
                self.send_buf[self.send_len + 1] = @intCast((payload_len >> 8) & 0xFF);
                self.send_buf[self.send_len + 2] = @intCast(payload_len & 0xFF);
                // Type: 0x01 (HEADERS)
                self.send_buf[self.send_len + 3] = 0x01;
                // Flags: 若有 body 仅置 END_HEADERS (0x04)；无 body 时置 END_STREAM | END_HEADERS (0x05)
                self.send_buf[self.send_len + 4] = if (has_data) 0x04 else 0x05;
                // Stream ID (31b)
                self.send_buf[self.send_len + 5] = @intCast((stream_id >> 24) & 0x7F);
                self.send_buf[self.send_len + 6] = @intCast((stream_id >> 16) & 0xFF);
                self.send_buf[self.send_len + 7] = @intCast((stream_id >> 8) & 0xFF);
                self.send_buf[self.send_len + 8] = @intCast(stream_id & 0xFF);

                // Payload
                @memcpy(self.send_buf[self.send_len + 9 .. self.send_len + 9 + self.hpack_req_len], self.hpack_req_buf[0..self.hpack_req_len]);
                self.send_len += 9 + self.hpack_req_len;

                // 若包含请求体，紧随其后发送包含 END_STREAM 的 DATA 帧
                if (has_data) {
                    const d_len = @as(u24, @intCast(data_payload.len));
                    self.send_buf[self.send_len + 0] = @intCast((d_len >> 16) & 0xFF);
                    self.send_buf[self.send_len + 1] = @intCast((d_len >> 8) & 0xFF);
                    self.send_buf[self.send_len + 2] = @intCast(d_len & 0xFF);
                    self.send_buf[self.send_len + 3] = 0x00; // DATA
                    self.send_buf[self.send_len + 4] = 0x01; // END_STREAM
                    self.send_buf[self.send_len + 5] = @intCast((stream_id >> 24) & 0x7F);
                    self.send_buf[self.send_len + 6] = @intCast((stream_id >> 16) & 0xFF);
                    self.send_buf[self.send_len + 7] = @intCast((stream_id >> 8) & 0xFF);
                    self.send_buf[self.send_len + 8] = @intCast(stream_id & 0xFF);
                    @memcpy(self.send_buf[self.send_len + 9 .. self.send_len + 9 + data_payload.len], data_payload);
                    self.send_len += 9 + data_payload.len;
                }
            }
        }
    }

    pub fn driveLoop(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        while (true) {
            switch (self.state) {
                .sending_preface => {
                    const flushed = try self.flushSend(epoll_fd, m);
                    if (!flushed) return;
                    // Preface 发送完成，切换至 active
                    self.state = .active;
                    self.fillStreams(m);
                },
                .active => {
                    // 1. 发送缓冲队列中的帧（HEADERS / SETTINGS ACK / WINDOW_UPDATE）
                    const flushed = try self.flushSend(epoll_fd, m);
                    // 2. 接收对端数据并处理 HTTP/2 帧（可能累计 WU pending）
                    const read_active = try self.driveRead(epoll_fd, m);
                    // 3. 尝试回扩 flow control 窗口（send_buf 可能刚腾出空间）
                    self.trySendWindowUpdates();
                    // 4. 如果有流完结，补充新流
                    self.fillStreams(m);
                    // 5. 发送本轮新排队的 WU / HEADERS
                    const flushed2 = try self.flushSend(epoll_fd, m);

                    // 6. 若 Stream ID 耗尽且在途流已排空，优雅重连 (RFC 7540 §5.1.1)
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

    fn flushSend(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        while (self.send_pos < self.send_len) {
            // Requests already committed to slots remain active so worker stop
            // can mark them aborted; never issue a new write past the window.
            if (m.measurement_end_ns != 0 and time.nanoTimestamp() >= m.measurement_end_ns) return false;
            const to_send = self.send_len - self.send_pos;
            const ptr = self.send_buf[self.send_pos..].ptr;

            const w: isize = if (self.ssl) |s|
                c.SSL_write(s, ptr, @intCast(to_send))
            else
                c.write(self.fd, ptr, to_send);

            if (w <= 0) {
                if (self.ssl) |s| {
                    const err = c.SSL_get_error(s, @intCast(w));
                    if (err == c.SSL_ERROR_WANT_WRITE) return false;
                } else {
                    const err = std.c._errno().*;
                    if (err == c.EAGAIN or err == c.EWOULDBLOCK) return false;
                }
                m.recordReadWriteErrorAt(time.nanoTimestamp());
                self.cleanup(epoll_fd);
                try self.startConnect(epoll_fd, m);
                return false;
            }
            self.send_pos += @intCast(w);
            m.recordBytesSentAt(@intCast(w), time.nanoTimestamp());
        }

        // 发送完毕，重置发送缓冲区
        self.send_pos = 0;
        self.send_len = 0;
        return true;
    }

    fn driveRead(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        while (true) {
            if (self.recv_len >= self.recv_buf.len) {
                // 防御缓冲区溢出，压缩已读数据
                self.recv_len = 0;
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
            try self.processFrames(epoll_fd, m);
        }
    }

    fn processFrames(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) !void {
        _ = epoll_fd;
        var offset: usize = 0;

        while (offset + 9 <= self.recv_len) {
            const frame_header = self.recv_buf[offset .. offset + 9];
            const length = (@as(usize, frame_header[0]) << 16) | (@as(usize, frame_header[1]) << 8) | @as(usize, frame_header[2]);
            const frame_type = frame_header[3];
            const flags = frame_header[4];
            const stream_id = (@as(u32, frame_header[5] & 0x7F) << 24) |
                (@as(u32, frame_header[6]) << 16) |
                (@as(u32, frame_header[7]) << 8) |
                @as(u32, frame_header[8]);

            if (offset + 9 + length > self.recv_len) {
                // 帧数据未全部到达，等待后续读取
                break;
            }

            const payload = self.recv_buf[offset + 9 .. offset + 9 + length];
            offset += 9 + length;

            // 处理各类型帧
            switch (frame_type) {
                0x04 => {
                    // SETTINGS 帧: 若非 ACK 则解析服务端参数并回复 SETTINGS ACK
                    if ((flags & 0x01) == 0) {
                        var p_idx: usize = 0;
                        while (p_idx + 6 <= payload.len) : (p_idx += 6) {
                            const id = (@as(u16, payload[p_idx]) << 8) | @as(u16, payload[p_idx + 1]);
                            const val = (@as(u32, payload[p_idx + 2]) << 24) |
                                (@as(u32, payload[p_idx + 3]) << 16) |
                                (@as(u32, payload[p_idx + 4]) << 8) |
                                @as(u32, payload[p_idx + 5]);
                            if (id == 0x03) { // SETTINGS_MAX_CONCURRENT_STREAMS
                                if (val > 0) {
                                    self.max_streams = @min(self.max_streams, @as(usize, @intCast(val)));
                                }
                            }
                        }
                        // 写入 9B SETTINGS ACK
                        if (self.send_len + 9 <= self.send_buf.len) {
                            const ack = [_]u8{ 0x00, 0x00, 0x00, 0x04, 0x01, 0x00, 0x00, 0x00, 0x00 };
                            @memcpy(self.send_buf[self.send_len .. self.send_len + 9], &ack);
                            self.send_len += 9;
                        }
                    }
                },
                0x06 => {
                    // PING 帧：非 ACK 时必须回 PING ACK（回显 8B payload）
                    if ((flags & 0x01) == 0 and length == 8) {
                        if (self.send_len + 9 + 8 <= self.send_buf.len) {
                            self.send_buf[self.send_len + 0] = 0x00;
                            self.send_buf[self.send_len + 1] = 0x00;
                            self.send_buf[self.send_len + 2] = 0x08;
                            self.send_buf[self.send_len + 3] = 0x06; // PING
                            self.send_buf[self.send_len + 4] = 0x01; // ACK
                            self.send_buf[self.send_len + 5] = 0x00;
                            self.send_buf[self.send_len + 6] = 0x00;
                            self.send_buf[self.send_len + 7] = 0x00;
                            self.send_buf[self.send_len + 8] = 0x00;
                            @memcpy(self.send_buf[self.send_len + 9 .. self.send_len + 17], payload[0..8]);
                            self.send_len += 17;
                        }
                    }
                },
                0x03 => {
                    // RST_STREAM：流被重置，释放槽位并计为完成（状态码 0 → other）
                    self.completeStream(stream_id, &.{}, m);
                },
                0x08 => {
                    // WINDOW_UPDATE：接受但不主动扩窗（压测响应体通常远小于初始窗口）
                },
                0x01 => {
                    // HEADERS 帧
                    const end_headers = (flags & 0x04) != 0;
                    const end_stream = (flags & 0x01) != 0;
                    if (!end_headers) {
                        // 头块未完成，缓冲等待 CONTINUATION
                        if (self.pending_hdr_len == 0 and
                            self.pending_hdr_len + payload.len <= self.pending_hdr_buf.len)
                        {
                            @memcpy(self.pending_hdr_buf[0..payload.len], payload);
                            self.pending_hdr_len = payload.len;
                            self.pending_hdr_stream = stream_id;
                            self.pending_hdr_end_stream = end_stream;
                        }
                    } else {
                        var hdr_payload = payload;
                        // 若存在前序拼接，合并 CONTINUATION 数据
                        if (self.pending_hdr_len > 0 and self.pending_hdr_stream == stream_id) {
                            if (self.pending_hdr_len + payload.len <= self.pending_hdr_buf.len) {
                                @memcpy(self.pending_hdr_buf[self.pending_hdr_len .. self.pending_hdr_len + payload.len], payload);
                                self.pending_hdr_len += payload.len;
                                hdr_payload = self.pending_hdr_buf[0..self.pending_hdr_len];
                            }
                            self.pending_hdr_len = 0;
                            self.pending_hdr_stream = 0;
                        }
                        self.setStreamStatus(stream_id, hpack.Hpack.parseStatus(hdr_payload));
                        if (end_stream) {
                            self.completeStream(stream_id, hdr_payload, m);
                        }
                    }
                },
                0x09 => {
                    // CONTINUATION 帧：追加到挂起的头块
                    if (self.pending_hdr_len > 0 and self.pending_hdr_stream == stream_id) {
                        if (self.pending_hdr_len + payload.len <= self.pending_hdr_buf.len) {
                            @memcpy(self.pending_hdr_buf[self.pending_hdr_len .. self.pending_hdr_len + payload.len], payload);
                            self.pending_hdr_len += payload.len;
                        }
                        if ((flags & 0x04) != 0) {
                            // 头块完成
                            const combined = self.pending_hdr_buf[0..self.pending_hdr_len];
                            self.setStreamStatus(self.pending_hdr_stream, hpack.Hpack.parseStatus(combined));
                            if (self.pending_hdr_end_stream) {
                                self.completeStream(self.pending_hdr_stream, combined, m);
                            }
                            self.pending_hdr_len = 0;
                            self.pending_hdr_stream = 0;
                            self.pending_hdr_end_stream = false;
                        }
                    }
                },
                0x00 => {
                    // DATA 帧：累计 flow control 已消费字节并尝试回扩窗口
                    self.conn_wu_pending += length;
                    self.addStreamWindowConsumed(stream_id, length);
                    self.trySendWindowUpdates();
                    // 检查 END_STREAM 标志位 (0x01)
                    if ((flags & 0x01) != 0) {
                        // 该流完整收包！
                        self.completeStream(stream_id, payload, m);
                    }
                },
                0x07 => {
                    // GOAWAY 帧，服务端要求关闭连接
                    return error.GoAwayReceived;
                },
                else => {},
            }
        }

        // 移走已解析的数据
        if (offset > 0) {
            const remaining = self.recv_len - offset;
            if (remaining > 0) {
                std.mem.copyForwards(u8, self.recv_buf[0..remaining], self.recv_buf[offset .. offset + remaining]);
            }
            self.recv_len = remaining;
        }
    }

    fn setStreamStatus(self: *Http2Conn, stream_id: u32, status: u16) void {
        for (self.stream_slots) |*slot| {
            if (slot.active and slot.stream_id == stream_id) {
                slot.last_status = status;
                return;
            }
        }
    }

    fn completeStream(self: *Http2Conn, stream_id: u32, payload: []const u8, m: *metrics.WorkerMetrics) void {
        const now = time.nanoTimestamp();
        for (self.stream_slots) |*slot| {
            if (slot.active and slot.stream_id == stream_id) {
                slot.active = false;
                self.active_stream_count -= 1;

                const lat = now - slot.start_ns;
                const lat_co = if (slot.sched_ns > 0 and now >= slot.sched_ns) now - slot.sched_ns else lat;
                // 优先用 HEADERS 解析的状态码；缺失则回退到 payload 探测
                const status = if (slot.last_status != 0) slot.last_status else hpack.Hpack.parseStatus(payload);
                slot.last_status = 0;
                slot.wu_pending = 0; // 流关闭，无需再扩该流窗口
                if (slot.measured) {
                    if (status == 0) {
                        m.recordFailureAtWithCo(lat, lat_co, now);
                    } else {
                        m.recordCompletionAtWithCo(status, lat, lat_co, now);
                    }
                }
                slot.measured = false;
                return;
            }
        }
    }

    /// 累计某流已消费的 DATA 字节（用于流级 flow control 回扩）
    fn addStreamWindowConsumed(self: *Http2Conn, stream_id: u32, n: usize) void {
        for (self.stream_slots) |*slot| {
            if (slot.active and slot.stream_id == stream_id) {
                slot.wu_pending += n;
                return;
            }
        }
    }

    /// 将一个 WINDOW_UPDATE 帧写入 send_buf；空间不足返回 false（保留 pending 以待重试）
    fn queueWindowUpdate(self: *Http2Conn, stream_id: u32, increment: u64) bool {
        if (increment == 0) return true;
        if (self.send_len + 13 > self.send_buf.len) return false;
        const inc: u32 = @intCast(@min(increment, @as(u64, 0x7FFFFFFF)));
        self.send_buf[self.send_len + 0] = 0x00;
        self.send_buf[self.send_len + 1] = 0x00;
        self.send_buf[self.send_len + 2] = 0x04; // Length: 4
        self.send_buf[self.send_len + 3] = 0x08; // Type: WINDOW_UPDATE
        self.send_buf[self.send_len + 4] = 0x00; // Flags: 0
        self.send_buf[self.send_len + 5] = @intCast((stream_id >> 24) & 0x7F);
        self.send_buf[self.send_len + 6] = @intCast((stream_id >> 16) & 0xFF);
        self.send_buf[self.send_len + 7] = @intCast((stream_id >> 8) & 0xFF);
        self.send_buf[self.send_len + 8] = @intCast(stream_id & 0xFF);
        self.send_buf[self.send_len + 9] = @intCast((inc >> 24) & 0x7F);
        self.send_buf[self.send_len + 10] = @intCast((inc >> 16) & 0xFF);
        self.send_buf[self.send_len + 11] = @intCast((inc >> 8) & 0xFF);
        self.send_buf[self.send_len + 12] = @intCast(inc & 0xFF);
        self.send_len += 13;
        return true;
    }

    /// 超过阈值时回扩连接级与流级窗口（RFC 7540 §6.9.1/§6.9.2），防止大响应体阻塞
    fn trySendWindowUpdates(self: *Http2Conn) void {
        const THRESHOLD: u64 = 32768;
        if (self.conn_wu_pending >= THRESHOLD) {
            if (self.queueWindowUpdate(0, self.conn_wu_pending)) {
                self.conn_wu_pending = 0;
            }
        }
        for (self.stream_slots) |*slot| {
            if (slot.active and slot.wu_pending >= THRESHOLD) {
                if (self.queueWindowUpdate(slot.stream_id, slot.wu_pending)) {
                    slot.wu_pending = 0;
                }
            }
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
            } else {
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
        self.last_activity_ns = 0;
        for (self.stream_slots) |*slot| {
            slot.active = false;
            slot.measured = false;
            slot.last_status = 0;
            slot.wu_pending = 0;
        }
    }
};

test "H2 WINDOW_UPDATE queued at threshold" {
    var conn = try Http2Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    conn.stream_slots[0].active = true;
    conn.stream_slots[0].stream_id = 1;
    conn.send_len = 0;
    conn.conn_wu_pending = 32768;
    conn.addStreamWindowConsumed(1, 32768);
    conn.trySendWindowUpdates();
    // 连接级(stream 0) + 流级(stream 1) 各 13 字节 = 26
    try std.testing.expectEqual(@as(usize, 26), conn.send_len);
    // 连接级 WU 帧校验
    try std.testing.expectEqual(@as(u8, 0x04), conn.send_buf[2]); // length=4
    try std.testing.expectEqual(@as(u8, 0x08), conn.send_buf[3]); // type WINDOW_UPDATE
    try std.testing.expectEqual(@as(u8, 0x00), conn.send_buf[5]); // stream_id=0
    // increment 32768 = 0x00008000
    try std.testing.expectEqual(@as(u8, 0x00), conn.send_buf[9]);
    try std.testing.expectEqual(@as(u8, 0x80), conn.send_buf[11]);
    try std.testing.expectEqual(@as(u8, 0x00), conn.send_buf[12]);
    try std.testing.expectEqual(@as(u64, 0), conn.conn_wu_pending);
    try std.testing.expectEqual(@as(u64, 0), conn.stream_slots[0].wu_pending);
}

test "H2 WINDOW_UPDATE below threshold not sent" {
    var conn = try Http2Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    conn.send_len = 0;
    conn.conn_wu_pending = 1000;
    conn.trySendWindowUpdates();
    try std.testing.expectEqual(@as(usize, 0), conn.send_len);
    try std.testing.expectEqual(@as(u64, 1000), conn.conn_wu_pending);
}

test "H2 slots use per-dispatch timestamps and stop at the window cutoff" {
    var m: metrics.WorkerMetrics = .{
        .measurement_active = true,
        .measurement_start_ns = 10,
        .measurement_end_ns = 30,
    };
    var slots = [_]StreamSlot{ .{}, .{}, .{} };
    try std.testing.expect(prepareRequestSlotAt(&slots[0], 1, 11, 11, &m));
    try std.testing.expect(prepareRequestSlotAt(&slots[1], 3, 20, 20, &m));
    try std.testing.expect(!prepareRequestSlotAt(&slots[2], 5, 30, 30, &m));
    try std.testing.expectEqual(@as(u64, 11), slots[0].start_ns);
    try std.testing.expectEqual(@as(u64, 20), slots[1].start_ns);
    try std.testing.expect(slots[0].measured and slots[1].measured);
    try std.testing.expect(!slots[2].active);

    var conn = try Http2Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    conn.send_buf[0] = 0xaa;
    conn.send_len = 1;
    conn.stream_slots[0] = slots[0];
    conn.active_stream_count = 1;
    var expired = metrics.WorkerMetrics{
        .measurement_active = true,
        .measurement_start_ns = 1,
        .measurement_end_ns = 2,
        .requests_sent = 1,
    };
    const flushed = try conn.flushSend(-1, &expired);
    try std.testing.expect(!flushed);
    try std.testing.expectEqual(@as(usize, 1), conn.send_len);
    try std.testing.expectEqual(@as(usize, 0), conn.send_pos);
    try std.testing.expect(conn.stream_slots[0].active);
}
