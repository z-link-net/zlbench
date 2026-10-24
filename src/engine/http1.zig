const std = @import("std");
pub const metrics = @import("../stats/metrics.zig");
pub const cli = @import("../cli.zig");
pub const time = @import("../stats/time.zig");
pub const address = @import("../proto/address.zig");
// 拆分后的子模块（engine/http1/）：本文件保留连接生命周期与事件泵。
pub const response = @import("http1/response.zig");
pub const session = @import("http1/session.zig");
// 再导出：保持 engine/http1.zig 对外符号不变。
pub const BodyMode = response.BodyMode;
pub const ChunkState = response.ChunkState;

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
    backoff,
    closed,
};

pub const RequestSample = struct {
    start_ns: u64,
    sched_ns: u64 = 0,
    measured: bool,
};

pub const Http1Conn = struct {
    allocator: std.mem.Allocator,
    id: usize,
    fd: c_int = -1,
    ssl: ?*c.SSL = null,
    ssl_ctx: ?*c.SSL_CTX = null,
    is_tls: bool = false,
    state: Http1State = .idle,

    target_addr: c.sockaddr_storage,
    target_addr_len: c.socklen_t,
    bind_ip: ?[]const u8 = null,
    host: []const u8 = "",
    method_is_head: bool = false,
    request_buf: []u8 = &.{},
    request_len: usize = 0,
    request_sent: usize = 0,

    recv_buf: [16384]u8 = undefined,
    recv_len: usize = 0,
    // 响应 body 流式分帧状态（支持 Content-Length / chunked / 任意大响应）
    body_mode: BodyMode = .headers,
    body_remaining: usize = 0, // fixed 模式剩余 body 字节
    chunk_remaining: usize = 0, // chunked 当前 chunk 剩余数据字节
    chunk_state: ChunkState = .size,
    // 1xx 中间响应：跳过该头块继续解析后续响应
    interim_1xx: bool = false,
    // 204/304/HEAD：无 body，头块解析完成即完成响应
    no_body: bool = false,

    start_time_ns: u64 = 0,
    hs_start_ns: u64 = 0,
    hs_done: bool = false,
    pipeline: usize = 1,
    in_flight: usize = 0,
    request_samples: []RequestSample,
    sample_head: usize = 0,
    sample_count: usize = 0,
    pending_request: bool = false,
    pending_measured: bool = false,
    pending_start_ns: u64 = 0,
    pending_sched_ns: u64 = 0,
    last_status: u16 = 200,
    metrics_ptr: ?*metrics.WorkerMetrics = null,
    awaiting_rate: bool = false,
    // 连接级指数退避与超时检测
    reconnect_attempts: u32 = 0,
    next_retry_ns: u64 = 0,
    last_activity_ns: u64 = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        id: usize,
        target_ip: []const u8,
        port: u16,
        bind_ip: ?[]const u8,
        is_tls: bool,
        ssl_ctx: ?*c.SSL_CTX,
        path: []const u8,
        host_header: []const u8,
        pipeline: usize,
        method: []const u8,
        headers: []const []const u8,
        data: ?[]const u8,
    ) !Http1Conn {
        // 双栈解析：IPv4/IPv6 字面量统一转 sockaddr_storage（fail-closed：解析失败即报错）
        const parsed = address.parseIpLiteral(target_ip, port) orelse return error.InvalidTargetIp;

        const pipeline_capacity = @max(1, pipeline);
        const samples = try allocator.alloc(RequestSample, pipeline_capacity);
        errdefer allocator.free(samples);
        var conn = Http1Conn{
            .allocator = allocator,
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
            .host = host_header,
            .method_is_head = std.ascii.eqlIgnoreCase(method, "HEAD"),
            .is_tls = is_tls,
            .ssl_ctx = ssl_ctx,
            .pipeline = pipeline_capacity,
            .request_samples = samples,
        };

        var req_list: std.ArrayListUnmanaged(u8) = .empty;
        errdefer req_list.deinit(allocator);

        try req_list.appendSlice(allocator, method);
        try req_list.append(allocator, ' ');
        try req_list.appendSlice(allocator, path);
        try req_list.appendSlice(allocator, " HTTP/1.1\r\nHost: ");
        try req_list.appendSlice(allocator, host_header);
        try req_list.appendSlice(allocator, "\r\nUser-Agent: zlbench/0.1.0\r\nAccept: */*\r\nConnection: keep-alive\r\n");

        for (headers) |hdr| {
            try req_list.appendSlice(allocator, hdr);
            try req_list.appendSlice(allocator, "\r\n");
        }

        if (data) |payload| {
            var cl_buf: [32]u8 = undefined;
            const cl_str = try std.fmt.bufPrint(&cl_buf, "Content-Length: {d}\r\n\r\n", .{payload.len});
            try req_list.appendSlice(allocator, cl_str);
            try req_list.appendSlice(allocator, payload);
        } else {
            try req_list.appendSlice(allocator, "\r\n");
        }

        conn.request_buf = try req_list.toOwnedSlice(allocator);
        conn.request_len = conn.request_buf.len;

        return conn;
    }

    pub fn initDefault(
        allocator: std.mem.Allocator,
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
        return init(allocator, id, target_ip, port, bind_ip, is_tls, ssl_ctx, path, host_header, pipeline, "GET", &.{}, null);
    }

    pub fn deinit(self: *Http1Conn) void {
        self.cleanup(-1);
        self.allocator.free(self.request_samples);
        self.request_samples = &.{};
        if (self.request_buf.len > 0) {
            self.allocator.free(self.request_buf);
            self.request_buf = &.{};
        }
    }

    pub fn startConnect(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        self.metrics_ptr = m;
        // 重连退避门：错误路径先 cleanup 置 .closed 再调本函数，借此识别"重连"并指数退避，防风暴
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
        const buf_size: c_int = 1024 * 1024;
        _ = c.setsockopt(self.fd, c.SOL_SOCKET, c.SO_RCVBUF, &buf_size, @sizeOf(c_int));
        _ = c.setsockopt(self.fd, c.SOL_SOCKET, c.SO_SNDBUF, &buf_size, @sizeOf(c_int));

        if (self.bind_ip) |bip| {
            // IP_BIND_ADDRESS_NO_PORT (Linux 4.2+): 延迟本地短暂端口分配至 connect()，防止单 IP 高并发端口耗尽（仅 IPv4 语义）
            if (self.target_addr.ss_family == c.AF_INET) {
                _ = c.setsockopt(self.fd, c.IPPROTO_IP, 24, &one, @sizeOf(c_int));
            }
            // 绑定地址族必须与目标一致，不一致时静默跳过绑定而不是绑错地址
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

    /// 内部失败时安排指数退避重连（cleanup + 退避态）
    fn scheduleReconnect(self: *Http1Conn, epoll_fd: c_int) void {
        self.cleanup(epoll_fd);
        self.reconnect_attempts += 1;
        const now = time.nanoTimestamp();
        const shift: u6 = @intCast(@min(self.reconnect_attempts, @as(u32, 6)));
        self.next_retry_ns = now + @min(@as(u64, 100_000_000) << shift, 5_000_000_000);
        self.state = .backoff;
    }

    /// 由 Worker 周期调用：超时检测 + 退避到期重试
    pub fn maintain(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics, now: u64, timeout_ns: u64) void {
        self.metrics_ptr = m;
        switch (self.state) {
            .backoff => {
                if (now >= self.next_retry_ns) {
                    self.startConnect(epoll_fd, m) catch {};
                }
            },
            .connecting_tcp, .tls_handshaking, .reading_response => {
                const expecting = (self.state == .reading_response and self.in_flight > 0) or
                    self.state == .connecting_tcp or self.state == .tls_handshaking;
                if (expecting and self.last_activity_ns != 0 and now - self.last_activity_ns > timeout_ns) {
                    m.recordTimeoutErrorAt(time.nanoTimestamp());
                    self.scheduleReconnect(epoll_fd);
                }
            },
            else => {},
        }
    }

    pub fn onTcpConnected(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        if (self.is_tls) {
            if (self.ssl == null and self.ssl_ctx != null) {
                self.ssl = c.SSL_new(self.ssl_ctx);
                _ = c.SSL_set_fd(self.ssl, self.fd);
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
            if (!self.hs_done) {
                self.hs_done = true;
                self.reconnect_attempts = 0; // 握手成功，清零退避计数
                const now = time.nanoTimestamp();
                m.recordHandshakeAt(now - self.hs_start_ns, now);
            }
            session.resetForNewRequest(self, epoll_fd, m);
            try self.driveLoop(epoll_fd, m);
        }
    }

    fn driveTlsHandshake(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        const ret = c.SSL_do_handshake(self.ssl);
        if (ret == 1) {
            if (!self.hs_done) {
                self.hs_done = true;
                self.reconnect_attempts = 0; // 握手成功，清零退避计数
                const now = time.nanoTimestamp();
                m.recordHandshakeAt(now - self.hs_start_ns, now);
            }
            session.resetForNewRequest(self, epoll_fd, m);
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
            m.recordConnectErrorAt(time.nanoTimestamp());
            self.cleanup(epoll_fd);
            try self.startConnect(epoll_fd, m);
            return false;
        }
    }

    /// 迭代驱动连接状态机，支持基于管道（Pipelining）的连续请求调度
    pub fn driveLoop(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        drive: while (true) {
            switch (self.state) {
                .sending_request => {
                    while (self.in_flight < self.pipeline) {
                        if (m.measurement_end_ns != 0 and time.nanoTimestamp() >= m.measurement_end_ns) return;
                        if (!session.beginPendingRequest(self, m)) {
                            if (!self.awaiting_rate) {
                                self.awaiting_rate = true;
                                m.awaiting_rate_count += 1;
                            }
                            if (self.in_flight > 0) {
                                self.state = .reading_response;
                                var ev = c.epoll_event{
                                    .events = c.EPOLLIN | c.EPOLLOUT | c.EPOLLERR | c.EPOLLHUP | c.EPOLLET,
                                    .data = .{ .u64 = @as(u64, @intCast(self.id)) },
                                };
                                _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_MOD, self.fd, &ev);
                                continue :drive;
                            }
                            return;
                        }
                        const finished = try self.driveSend(epoll_fd, m);
                        if (!finished) return;
                        session.commitPendingRequest(self, m);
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
                    try session.commitResponseSample(self, m, self.last_status, now);
                    self.body_mode = .headers;
                    self.body_remaining = 0;
                    self.chunk_remaining = 0;
                    self.chunk_state = .size;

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
                .connecting_tcp, .tls_handshaking, .idle, .backoff, .closed => return,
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
                    if (session.hasMeasuredInflight(self)) if (session.hasMeasuredInflight(self)) m.recordReadWriteErrorAt(time.nanoTimestamp());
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
                    m.recordReadWriteErrorAt(time.nanoTimestamp());
                    self.cleanup(epoll_fd);
                    try self.startConnect(epoll_fd, m);
                    return false;
                }
                bytes_written = w;
            }

            self.request_sent += @intCast(bytes_written);
            m.recordBytesSentAt(@intCast(bytes_written), time.nanoTimestamp());
        }

        return true;
    }

    pub fn driveRead(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        while (true) {
            // 先就地解析已缓冲数据（支持 Pipelining 残留与多次 read 合并）
            if (try response.checkResponseComplete(self, m)) return true;

            if (self.recv_len >= self.recv_buf.len) {
                // 缓冲区满但仍未完成响应：响应头过大或 body 分帧异常
                m.recordReadWriteErrorAt(time.nanoTimestamp());
                self.cleanup(epoll_fd);
                try self.startConnect(epoll_fd, m);
                return false;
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
            m.recordBytesReceivedAt(@intCast(bytes_read), time.nanoTimestamp());
        }
    }

    pub fn handleEvent(self: *Http1Conn, epoll_fd: c_int, events: u32, m: *metrics.WorkerMetrics) anyerror!void {
        self.metrics_ptr = m;
        self.last_activity_ns = time.nanoTimestamp();
        if ((events & (c.EPOLLERR | c.EPOLLHUP)) != 0) {
            if (self.state == .connecting_tcp) {
                m.recordConnectErrorAt(time.nanoTimestamp());
            } else if (session.hasMeasuredInflight(self)) {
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
            .sending_request, .reading_response => {
                try self.driveLoop(epoll_fd, m);
            },
            .idle, .backoff, .closed => {},
        }
    }

    /// 空闲时由 Worker 调用，retry 因限速挂起的请求
    pub fn tick(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) void {
        if (self.awaiting_rate) {
            self.driveLoop(epoll_fd, m) catch {};
        }
    }

    pub fn cleanup(self: *Http1Conn, epoll_fd: c_int) void {
        if (self.metrics_ptr) |m| {
            const now = time.nanoTimestamp();
            for (0..self.sample_count) |offset| {
                const sample = self.request_samples[(self.sample_head + offset) % self.request_samples.len];
                if (sample.measured) m.recordFailureAt(now - sample.start_ns, now);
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
        self.in_flight = 0;
        self.sample_head = 0;
        self.sample_count = 0;
        self.pending_request = false;
        self.pending_measured = false;
        self.pending_start_ns = 0;
        self.request_sent = 0;
        self.recv_len = 0;
        self.body_mode = .headers;
        self.body_remaining = 0;
        self.chunk_remaining = 0;
        self.chunk_state = .size;
        self.interim_1xx = false;
        self.no_body = false;
        self.last_activity_ns = 0;
    }
};

test "H1 startConnect applies backoff gate on closed state" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 9, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    var m: metrics.WorkerMetrics = .{};
    conn.state = .closed; // 模拟失败后 cleanup 的状态
    conn.reconnect_attempts = 0;
    // startConnect 应被门控拦下，置 .backoff 且不创建 socket
    try conn.startConnect(0, &m);
    try std.testing.expectEqual(Http1State.backoff, conn.state);
    try std.testing.expectEqual(@as(u32, 1), conn.reconnect_attempts);
    try std.testing.expect(conn.next_retry_ns > 0);
    try std.testing.expectEqual(@as(c_int, -1), conn.fd);
}

test "H1 backoff grows across consecutive failures" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 9, null, false, null, "/", "127.0.0.1", 1);
    defer conn.deinit();
    conn.reconnect_attempts = 0;
    conn.scheduleReconnect(0); // epoll_fd 未用（fd=-1，cleanup 为 no-op）
    const t1 = conn.next_retry_ns;
    conn.scheduleReconnect(0);
    const t2 = conn.next_retry_ns;
    try std.testing.expect(t2 > t1);
    try std.testing.expectEqual(@as(u32, 2), conn.reconnect_attempts);
}
