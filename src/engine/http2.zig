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
    closed,
};

pub const StreamSlot = struct {
    stream_id: u32 = 0,
    start_ns: u64 = 0,
    active: bool = false,
};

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

    // 缓冲区
    hpack_req_buf: [256]u8 = undefined,
    hpack_req_len: usize = 0,

    send_buf: [32768]u8 = undefined,
    send_len: usize = 0,
    send_pos: usize = 0,

    recv_buf: [32768]u8 = undefined,
    recv_len: usize = 0,

    hs_start_ns: u64 = 0,
    hs_done: bool = false,
    allocator: std.mem.Allocator,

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
        };

        for (conn.stream_slots) |*s| {
            s.* = .{};
        }

        // 预生成标准 GET 请求的 HPACK 头块 (兼容 TLS 与明文 h2c)
        conn.hpack_req_len = try hpack.Hpack.encodeGetRequest(&conn.hpack_req_buf, host, path, ssl_ctx != null);

        return conn;
    }

    pub fn deinit(self: *Http2Conn) void {
        self.allocator.free(self.stream_slots);
    }

    pub fn startConnect(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        self.cleanup(epoll_fd);

        const sock = c.socket(c.AF_INET, c.SOCK_STREAM | c.SOCK_NONBLOCK, 0);
        if (sock < 0) {
            m.errors_connect += 1;
            return error.SocketCreationFailed;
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
                    m.errors_connect += 1;
                    return error.EpollCtlFailed;
                }
            } else {
                m.errors_connect += 1;
                self.cleanup(epoll_fd);
            }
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
                const now = time.nanoTimestamp();
                m.recordHandshake(now - self.hs_start_ns);
            }
            try self.onTlsDone(epoll_fd, m);
        }
    }

    fn driveTlsHandshake(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        const ret = c.SSL_do_handshake(self.ssl);
        if (ret == 1) {
            if (!self.hs_done) {
                self.hs_done = true;
                const now = time.nanoTimestamp();
                m.recordHandshake(now - self.hs_start_ns);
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
            m.errors_connect += 1;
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
        const now = time.nanoTimestamp();
        for (self.stream_slots) |*slot| {
            if (!slot.active and self.active_stream_count < self.max_streams) {
                // 空间足够容纳 HEADERS 帧 (9B frame header + hpack payload)
                if (self.send_len + 9 + self.hpack_req_len > self.send_buf.len) break;

                const stream_id = self.next_stream_id;
                self.next_stream_id += 2; // 客户端只分配奇数流

                slot.stream_id = stream_id;
                slot.start_ns = now;
                slot.active = true;
                self.active_stream_count += 1;
                m.requests_sent += 1;

                // 写入 HEADERS 帧
                // Length (24b)
                const payload_len = @as(u24, @intCast(self.hpack_req_len));
                self.send_buf[self.send_len + 0] = @intCast((payload_len >> 16) & 0xFF);
                self.send_buf[self.send_len + 1] = @intCast((payload_len >> 8) & 0xFF);
                self.send_buf[self.send_len + 2] = @intCast(payload_len & 0xFF);
                // Type: 0x01 (HEADERS)
                self.send_buf[self.send_len + 3] = 0x01;
                // Flags: END_STREAM (0x01) | END_HEADERS (0x04) = 0x05
                self.send_buf[self.send_len + 4] = 0x05;
                // Stream ID (31b)
                self.send_buf[self.send_len + 5] = @intCast((stream_id >> 24) & 0x7F);
                self.send_buf[self.send_len + 6] = @intCast((stream_id >> 16) & 0xFF);
                self.send_buf[self.send_len + 7] = @intCast((stream_id >> 8) & 0xFF);
                self.send_buf[self.send_len + 8] = @intCast(stream_id & 0xFF);

                // Payload
                @memcpy(self.send_buf[self.send_len + 9 .. self.send_len + 9 + self.hpack_req_len], self.hpack_req_buf[0..self.hpack_req_len]);
                self.send_len += 9 + self.hpack_req_len;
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
                    // 1. 发送缓冲队列中的帧（HEADERS / SETTINGS ACK）
                    const flushed = try self.flushSend(epoll_fd, m);
                    // 2. 接收对端数据并处理 HTTP/2 帧
                    const read_active = try self.driveRead(epoll_fd, m);
                    // 3. 如果有流完结，补充新流
                    self.fillStreams(m);

                    if (!flushed or !read_active) {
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
                .connecting_tcp, .tls_handshaking, .idle, .closed => return,
            }
        }
    }

    fn flushSend(self: *Http2Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        while (self.send_pos < self.send_len) {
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
                m.errors_read_write += 1;
                self.cleanup(epoll_fd);
                try self.startConnect(epoll_fd, m);
                return false;
            }
            self.send_pos += @intCast(w);
            m.bytes_sent += @intCast(w);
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
            m.bytes_received += @intCast(r);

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
                    // SETTINGS 帧: 若非 ACK 则回复 SETTINGS ACK
                    if ((flags & 0x01) == 0) {
                        // 写入 9B SETTINGS ACK
                        if (self.send_len + 9 <= self.send_buf.len) {
                            const ack = [_]u8{ 0x00, 0x00, 0x00, 0x04, 0x01, 0x00, 0x00, 0x00, 0x00 };
                            @memcpy(self.send_buf[self.send_len .. self.send_len + 9], &ack);
                            self.send_len += 9;
                        }
                    }
                },
                0x01, 0x00 => {
                    // HEADERS (0x01) 或 DATA (0x00) 帧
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

    fn completeStream(self: *Http2Conn, stream_id: u32, payload: []const u8, m: *metrics.WorkerMetrics) void {
        const now = time.nanoTimestamp();
        for (self.stream_slots) |*slot| {
            if (slot.active and slot.stream_id == stream_id) {
                slot.active = false;
                self.active_stream_count -= 1;

                const lat = now - slot.start_ns;
                const status = hpack.Hpack.parseStatus(payload);
                m.recordCompletion(status, lat, payload.len);
                return;
            }
        }
    }

    pub fn handleEvent(self: *Http2Conn, epoll_fd: c_int, events: u32, m: *metrics.WorkerMetrics) anyerror!void {
        if ((events & (c.EPOLLERR | c.EPOLLHUP)) != 0) {
            if (self.state == .connecting_tcp) {
                m.errors_connect += 1;
            } else {
                m.errors_read_write += 1;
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
                    m.errors_connect += 1;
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
            .idle, .closed => {},
        }
    }

    pub fn cleanup(self: *Http2Conn, epoll_fd: c_int) void {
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
        for (self.stream_slots) |*slot| {
            slot.active = false;
        }
    }
};
