const std = @import("std");
pub const metrics = @import("../stats/metrics.zig");
pub const cli = @import("../cli.zig");
pub const time = @import("../stats/time.zig");

pub const c = @cImport({
    @cInclude("sys/epoll.h");
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("netinet/tcp.h");
    @cInclude("arpa/inet.h");
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("errno.h");
    @cInclude("openssl/ssl.h");
    @cInclude("openssl/err.h");
});

pub const Http1State = enum {
    idle,
    connecting_tcp,
    tls_handshaking,
    sending_request,
    reading_response,
    closed,
};

pub const Http1Conn = struct {
    id: usize,
    fd: c_int = -1,
    ssl: ?*c.SSL = null,
    ssl_ctx: ?*c.SSL_CTX = null,
    is_tls: bool = false,
    state: Http1State = .idle,

    target_addr: c.sockaddr_in,
    bind_ip: ?[]const u8 = null,
    request_buf: [1024]u8 = undefined,
    request_len: usize = 0,
    request_sent: usize = 0,

    recv_buf: [16384]u8 = undefined,
    recv_len: usize = 0,
    content_length: isize = -1,
    header_end_idx: ?usize = null,

    start_time_ns: u64 = 0,
    hs_start_ns: u64 = 0,
    hs_done: bool = false,
    pipeline: usize = 1,
    in_flight: usize = 0,
    last_status: u16 = 200,
    last_resp_bytes: usize = 0,

    pub fn init(
        id: usize,
        target_ip: []const u8,
        port: u16,
        bind_ip: ?[]const u8,
        is_tls: bool,
        ssl_ctx: ?*c.SSL_CTX,
        path: []const u8,
        host_header: []const u8,
        pipeline: usize,
    ) !Http1Conn {
        var addr: c.sockaddr_in = std.mem.zeroes(c.sockaddr_in);
        addr.sin_family = c.AF_INET;
        addr.sin_port = std.mem.nativeToBig(u16, port);
        const ip_c = try std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}", .{target_ip}, 0);
        defer std.heap.c_allocator.free(ip_c);
        if (c.inet_pton(c.AF_INET, ip_c.ptr, &addr.sin_addr) <= 0) {
            return error.InvalidTargetIp;
        }

        var conn = Http1Conn{
            .id = id,
            .target_addr = addr,
            .bind_ip = bind_ip,
            .is_tls = is_tls,
            .ssl_ctx = ssl_ctx,
            .pipeline = @max(1, pipeline),
        };

        const req_str = try std.fmt.bufPrint(&conn.request_buf, "GET {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: zlbench/0.1.0\r\nAccept: */*\r\nConnection: keep-alive\r\n\r\n", .{ path, host_header });
        conn.request_len = req_str.len;

        return conn;
    }

    pub fn startConnect(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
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
        const buf_size: c_int = 1024 * 1024;
        _ = c.setsockopt(self.fd, c.SOL_SOCKET, c.SO_RCVBUF, &buf_size, @sizeOf(c_int));
        _ = c.setsockopt(self.fd, c.SOL_SOCKET, c.SO_SNDBUF, &buf_size, @sizeOf(c_int));

        if (self.bind_ip) |bip| {
            // IP_BIND_ADDRESS_NO_PORT (Linux 4.2+): 延迟本地短暂端口分配至 connect()，防止单 IP 高并发端口耗尽
            _ = c.setsockopt(self.fd, c.IPPROTO_IP, 24, &one, @sizeOf(c_int));

            var baddr: c.sockaddr_in = std.mem.zeroes(c.sockaddr_in);
            baddr.sin_family = c.AF_INET;
            baddr.sin_port = 0;
            const bip_c = try std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}", .{bip}, 0);
            defer std.heap.c_allocator.free(bip_c);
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

    pub fn onTcpConnected(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        if (self.is_tls) {
            if (self.ssl == null and self.ssl_ctx != null) {
                self.ssl = c.SSL_new(self.ssl_ctx);
                _ = c.SSL_set_fd(self.ssl, self.fd);
                _ = c.SSL_set_connect_state(self.ssl);
            }
            self.state = .tls_handshaking;
            _ = try self.driveTlsHandshake(epoll_fd, m);
        } else {
            if (!self.hs_done) {
                self.hs_done = true;
                const now = time.nanoTimestamp();
                m.recordHandshake(now - self.hs_start_ns);
            }
            self.resetForNewRequest(epoll_fd, m);
            try self.driveLoop(epoll_fd, m);
        }
    }

    fn driveTlsHandshake(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        const ret = c.SSL_do_handshake(self.ssl);
        if (ret == 1) {
            if (!self.hs_done) {
                self.hs_done = true;
                const now = time.nanoTimestamp();
                m.recordHandshake(now - self.hs_start_ns);
            }
            self.resetForNewRequest(epoll_fd, m);
            try self.driveLoop(epoll_fd, m);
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

    fn resetForNewRequest(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) void {
        _ = epoll_fd;
        _ = m;
        self.state = .sending_request;
        self.request_sent = 0;
        self.recv_len = 0;
        self.content_length = -1;
        self.header_end_idx = null;
        self.start_time_ns = time.nanoTimestamp();
    }

    /// 迭代驱动连接状态机，支持基于管道（Pipelining）的连续请求调度
    pub fn driveLoop(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        while (true) {
            switch (self.state) {
                .sending_request => {
                    while (self.in_flight < self.pipeline) {
                        const finished = try self.driveSend(epoll_fd, m);
                        if (!finished) return;
                        self.in_flight += 1;
                        m.requests_sent += 1;
                        self.request_sent = 0;
                    }
                    self.state = .reading_response;
                    var ev = c.epoll_event{
                        .events = c.EPOLLIN | c.EPOLLERR | c.EPOLLHUP | c.EPOLLET,
                        .data = .{ .u64 = @as(u64, @intCast(self.id)) },
                    };
                    _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_MOD, self.fd, &ev);
                },
                .reading_response => {
                    const finished = try self.driveRead(epoll_fd, m);
                    if (!finished) return;
                    // 请求完结，记录指标
                    const now = time.nanoTimestamp();
                    const lat = now - self.start_time_ns;
                    m.recordCompletion(self.last_status, lat, self.last_resp_bytes);

                    if (self.in_flight > 0) {
                        self.in_flight -= 1;
                    }
                    self.start_time_ns = now;
                    self.header_end_idx = null;
                    self.content_length = -1;

                    if (self.in_flight < self.pipeline) {
                        self.state = .sending_request;
                        self.request_sent = 0;
                        var ev = c.epoll_event{
                            .events = c.EPOLLOUT | c.EPOLLIN | c.EPOLLERR | c.EPOLLHUP | c.EPOLLET,
                            .data = .{ .u64 = @as(u64, @intCast(self.id)) },
                        };
                        _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_MOD, self.fd, &ev);
                    } else if (self.recv_len > 0) {
                        // 缓冲区还有紧随其后的响应数据，继续就地解析
                        continue;
                    }
                },
                .connecting_tcp, .tls_handshaking, .idle, .closed => return,
            }
        }
    }

    pub fn driveSend(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        while (self.request_sent < self.request_len) {
            const to_send = self.request_len - self.request_sent;
            const ptr = self.request_buf[self.request_sent..].ptr;

            var bytes_written: isize = 0;
            if (self.is_tls and self.ssl != null) {
                const w = c.SSL_write(self.ssl, ptr, @intCast(to_send));
                if (w <= 0) {
                    const err = c.SSL_get_error(self.ssl, w);
                    if (err == c.SSL_ERROR_WANT_WRITE) {
                        var ev = c.epoll_event{
                            .events = c.EPOLLOUT | c.EPOLLERR | c.EPOLLHUP | c.EPOLLET,
                            .data = .{ .u64 = @as(u64, @intCast(self.id)) },
                        };
                        _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_MOD, self.fd, &ev);
                        return false;
                    }
                    m.errors_read_write += 1;
                    self.cleanup(epoll_fd);
                    try self.startConnect(epoll_fd, m);
                    return false;
                }
                bytes_written = w;
            } else {
                const w = c.write(self.fd, ptr, to_send);
                if (w < 0) {
                    const err = std.c._errno().*;
                    if (err == c.EAGAIN or err == c.EWOULDBLOCK) {
                        var ev = c.epoll_event{
                            .events = c.EPOLLOUT | c.EPOLLERR | c.EPOLLHUP | c.EPOLLET,
                            .data = .{ .u64 = @as(u64, @intCast(self.id)) },
                        };
                        _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_MOD, self.fd, &ev);
                        return false;
                    }
                    m.errors_read_write += 1;
                    self.cleanup(epoll_fd);
                    try self.startConnect(epoll_fd, m);
                    return false;
                }
                bytes_written = w;
            }

            self.request_sent += @intCast(bytes_written);
            m.bytes_sent += @intCast(bytes_written);
        }

        return true;
    }

    pub fn driveRead(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        while (true) {
            if (self.recv_len >= self.recv_buf.len) {
                self.recv_len = 0;
            }
            const space = self.recv_buf.len - self.recv_len;
            const ptr = self.recv_buf[self.recv_len..].ptr;

            var bytes_read: isize = 0;
            if (self.is_tls and self.ssl != null) {
                const r = c.SSL_read(self.ssl, ptr, @intCast(space));
                if (r <= 0) {
                    const err = c.SSL_get_error(self.ssl, r);
                    if (err == c.SSL_ERROR_WANT_READ) return false;
                    self.cleanup(epoll_fd);
                    try self.startConnect(epoll_fd, m);
                    return false;
                }
                bytes_read = r;
            } else {
                const r = c.read(self.fd, ptr, space);
                if (r < 0) {
                    const err = std.c._errno().*;
                    if (err == c.EAGAIN or err == c.EWOULDBLOCK) return false;
                    self.cleanup(epoll_fd);
                    try self.startConnect(epoll_fd, m);
                    return false;
                } else if (r == 0) {
                    self.cleanup(epoll_fd);
                    try self.startConnect(epoll_fd, m);
                    return false;
                }
                bytes_read = r;
            }

            self.recv_len += @intCast(bytes_read);

            if (try self.checkResponseComplete(m)) {
                return true;
            }
        }
    }

    fn checkResponseComplete(self: *Http1Conn, m: *metrics.WorkerMetrics) !bool {
        _ = m;
        const data = self.recv_buf[0..self.recv_len];

        if (self.header_end_idx == null) {
            if (std.mem.indexOf(u8, data, "\r\n\r\n")) |idx| {
                self.header_end_idx = idx + 4;

                // 探测 HTTP 状态码 (例如 "HTTP/1.1 200 OK")
                if (data.len >= 12 and std.mem.startsWith(u8, data, "HTTP/1.")) {
                    self.last_status = std.fmt.parseInt(u16, data[9..12], 10) catch 200;
                } else {
                    self.last_status = 200;
                }

                const header_slice = data[0 .. idx + 2];
                if (std.mem.indexOf(u8, header_slice, "Content-Length:") orelse std.mem.indexOf(u8, header_slice, "content-length:")) |cl_idx| {
                    const cl_line = header_slice[cl_idx..];
                    if (std.mem.indexOf(u8, cl_line, "\r\n")) |end_line| {
                        const trimmed = std.mem.trim(u8, cl_line["Content-Length:".len..end_line], " ");
                        self.content_length = std.fmt.parseInt(isize, trimmed, 10) catch -1;
                    }
                } else {
                    self.content_length = 0;
                }
            } else {
                return false;
            }
        }

        if (self.header_end_idx) |h_end| {
            if (self.content_length >= 0) {
                const required_len = h_end + @as(usize, @intCast(self.content_length));
                if (self.recv_len >= required_len) {
                    self.last_resp_bytes = required_len;
                    const excess = self.recv_len - required_len;
                    if (excess > 0) {
                        std.mem.copyForwards(u8, self.recv_buf[0..excess], self.recv_buf[required_len..self.recv_len]);
                    }
                    self.recv_len = excess;
                    return true;
                }
            }
        }

        return false;
    }

    pub fn handleEvent(self: *Http1Conn, epoll_fd: c_int, events: u32, m: *metrics.WorkerMetrics) anyerror!void {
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
            .sending_request, .reading_response => {
                try self.driveLoop(epoll_fd, m);
            },
            .idle, .closed => {},
        }
    }

    pub fn cleanup(self: *Http1Conn, epoll_fd: c_int) void {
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
        self.in_flight = 0;
        self.request_sent = 0;
        self.recv_len = 0;
        self.header_end_idx = null;
        self.content_length = -1;
    }
};
