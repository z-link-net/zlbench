//! HTTP/1.1 压测引擎：连接生命周期与事件泵。
const std = @import("std");
pub const metrics = @import("../stats/metrics.zig");
pub const cli = @import("../cli.zig");
pub const time = @import("../stats/time.zig");
pub const address = @import("../proto/address.zig");
const conn_fsm = @import("conn_fsm.zig");
// 拆分后的子模块（engine/http1/）：本文件保留连接生命周期与事件泵。
pub const response = @import("http1/response.zig");
pub const session = @import("http1/session.zig");
// 再导出：保持 engine/http1.zig 对外符号不变。
pub const BodyMode = response.BodyMode;
pub const ChunkState = response.ChunkState;

// C 绑定统一收口在 engine/csys.zig：跨模块传递的 opaque 类型必须来自同一个 @cImport 块。
pub const c = @import("csys.zig").c;
const swallowed = @import("../swallowed.zig");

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
    /// 内核 socket 收发缓冲（0 = 协议默认）。由 worker 按 --sock-buf 注入。
    sock_buf_bytes: c_int = 0,
    host: []const u8 = "",
    method_is_head: bool = false,
    request_buf: []u8 = &.{},
    request_len: usize = 0,
    request_sent: usize = 0,

    /// 响应接收缓冲：堆上按需增长（8KB 起 / 64KB 封顶）。曾内联 64KB 数组，
    /// 每个连接常驻 64KB，是 -c 2000 下 VmRSS 135MB 的主因。
    recv_buf: []u8 = &.{},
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
    /// 服务端以 `Connection: close` 宣告本次响应后收链（keepalive 窗口到期或请求数超限）。
    /// 闭环压测若忽略它，下一个请求会被写进「必关」的连接里，100% 拿不到响应并被记成
    /// requests_failed（读侧 EOF 分支不记 errors_read_write，所以看起来像无来由的尾数失败）。
    server_requested_close: bool = false,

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
    await_start_ns: u64 = 0,
    await_last_ns: u64 = 0,
    await_max_ns: u64 = 0,
    // 连接级指数退避与超时检测
    reconnect_attempts: u32 = 0,
    next_retry_ns: u64 = 0,
    last_activity_ns: u64 = 0,
    stall_diag_logged: bool = false,
    worker_tag: u16 = 0,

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
        conn.recv_buf = try allocator.alloc(u8, conn_fsm.recv_buf_initial);
        errdefer allocator.free(conn.recv_buf);

        var req_list: std.ArrayListUnmanaged(u8) = .empty;
        errdefer req_list.deinit(allocator);

        try req_list.appendSlice(allocator, method);
        try req_list.append(allocator, ' ');
        try req_list.appendSlice(allocator, path);
        try req_list.appendSlice(allocator, " HTTP/1.1\r\nHost: ");
        try req_list.appendSlice(allocator, host_header);
        try req_list.appendSlice(allocator, "\r\nUser-Agent: zlbench/");
        try req_list.appendSlice(allocator, cli.ZLBENCH_VERSION);
        try req_list.appendSlice(allocator, "\r\nAccept: */*\r\nConnection: keep-alive\r\n");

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
        if (self.recv_buf.len > 0) {
            self.allocator.free(self.recv_buf);
            self.recv_buf = &.{};
        }
    }

    pub fn startConnect(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        self.metrics_ptr = m;
        // 重连退避门：错误路径先 cleanup 置 .closed 再调本函数，借此识别"重连"并指数退避，防风暴
        if (conn_fsm.gateReconnect(self, time.nanoTimestamp())) return;
        if (self.awaiting_rate) {
            self.awaiting_rate = false;
            self.await_start_ns = 0;
            m.awaiting_rate_count -= 1;
        }
        self.cleanup(epoll_fd);

        // 建链原语见 engine/conn_fsm.zig：非阻塞 socket + 通用选项 + 源地址绑定。
        // 默认 512KB（原 1MB）：LAN/环回够用，-c 2000 时能少占一倍内核 socket 上限
        const sock = conn_fsm.openStreamSocket(self, 512 * 1024);
        if (sock < 0) {
            m.recordConnectErrorAt(time.nanoTimestamp());
            self.scheduleReconnect(epoll_fd);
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
                self.scheduleReconnect(epoll_fd);
            },
        }
    }

    /// 内部失败时安排指数退避重连（cleanup + 退避态）
    fn scheduleReconnect(self: *Http1Conn, epoll_fd: c_int) void {
        self.cleanup(epoll_fd);
        conn_fsm.armBackoff(self, time.nanoTimestamp());
    }

    /// 由 Worker 周期调用：超时检测 + 退避到期重试
    pub fn maintain(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics, now: u64, timeout_ns: u64) void {
        self.metrics_ptr = m;
        switch (self.state) {
            .backoff => {
                if (conn_fsm.backoffExpired(self, now)) {
                    self.startConnect(epoll_fd, m) catch {
                        swallowed.note(.http_connect);
                    };
                }
            },
            .connecting_tcp, .tls_handshaking, .reading_response => {
                const expecting = (self.state == .reading_response and self.in_flight > 0) or
                    self.state == .connecting_tcp or self.state == .tls_handshaking;
                if (expecting and conn_fsm.isIdleTimeout(self, now, timeout_ns)) {
                    self.logTcpDiag("H1_TIMEOUT_DIAG", m, now);
                    m.recordTimeoutErrorAt(time.nanoTimestamp());
                    self.scheduleReconnect(epoll_fd);
                } else if (expecting and !self.stall_diag_logged and self.last_activity_ns != 0 and now > self.last_activity_ns + 500 * std.time.ns_per_ms) {
                    self.stall_diag_logged = true;
                    self.logTcpDiag("H1_STALL_DIAG", m, now);
                }
            },
            else => {},
        }
    }

    pub fn onTcpConnected(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        if (self.is_tls) {
            if (self.ssl == null and self.ssl_ctx != null) {
                conn_fsm.setupClientSsl(self, self.ssl_ctx, null);
            }
            self.state = .tls_handshaking;
            _ = try self.driveTlsHandshake(epoll_fd, m);
        } else {
            conn_fsm.noteHandshakeDone(self, m, time.nanoTimestamp());
            session.resetForNewRequest(self, epoll_fd, m);
            try self.driveLoop(epoll_fd, m);
        }
    }

    fn driveTlsHandshake(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        switch (conn_fsm.stepTlsHandshake(self)) {
            .done => {
                conn_fsm.noteHandshakeDone(self, m, time.nanoTimestamp());
                // 握手期 armTlsInterest 只挂了单侧，这里恢复常驻读写兴趣
                conn_fsm.armResident(self, epoll_fd, c.EPOLL_CTL_MOD);
                session.resetForNewRequest(self, epoll_fd, m);
                try self.driveLoop(epoll_fd, m);
                return true;
            },
            .want_read, .want_write => |want| {
                conn_fsm.armTlsInterest(self, epoll_fd, want);
                return false;
            },
            .fatal => {
                m.recordConnectErrorAt(time.nanoTimestamp());
                self.cleanup(epoll_fd);
                try self.startConnect(epoll_fd, m);
                return false;
            },
        }
    }

    fn logTcpDiag(self: *Http1Conn, comptime tag: []const u8, m: *metrics.WorkerMetrics, now: u64) void {
        _ = m;
        var raw: [256]u8 = [_]u8{0} ** 256;
        var opt_len: c.socklen_t = raw.len;
        _ = c.getsockopt(self.fd, c.IPPROTO_TCP, c.TCP_INFO, &raw, &opt_len);
        const r32 = struct {
            fn get(buf: *const [256]u8, off: usize) u32 {
                return std.mem.readInt(u32, buf[off..][0..4], .little);
            }
        }.get;
        var sin: c.sockaddr_in = std.mem.zeroes(c.sockaddr_in);
        var slen: c.socklen_t = @sizeOf(c.sockaddr_in);
        _ = c.getsockname(self.fd, @ptrCast(&sin), &slen);
        const local_port: u16 = std.mem.bigToNative(u16, sin.sin_port);
        const idle_ms = if (self.last_activity_ns != 0 and now > self.last_activity_ns) (now - self.last_activity_ns) / std.time.ns_per_ms else 0;
        const state_name: []const u8 = @tagName(self.state);
        std.log.warn(tag ++ "|ts_ns={d}|worker={d}|conn={d}|state={s}|inflight={d}|samples={d}|request_len={d}|idle_ms={d}|tcp_state={d}|unacked={d}|retrans={d}|total_retrans={d}|backoff={d}|rto_us={d}|last_data_sent_ms={d}|last_ack_recv_ms={d}|last_data_recv_ms={d}|notsent={d}|snd_wnd={d}|rcv_wnd={d}|snd_cwnd={d}|segs_out={d}|data_segs_out={d}|bytes_sent={d}|bytes_acked={d}|bytes_retrans={d}|local_port={d}|await_max_ms={d}|await_last_ms={d}", .{
            now,
            self.worker_tag,
            self.id,
            state_name,
            self.in_flight,
            self.sample_count,
            self.request_len,
            idle_ms,
            raw[0],
            r32(&raw, 24),
            r32(&raw, 36),
            r32(&raw, 100),
            raw[4],
            r32(&raw, 8),
            r32(&raw, 44),
            r32(&raw, 56),
            r32(&raw, 52),
            r32(&raw, 144),
            r32(&raw, 228),
            r32(&raw, 232),
            r32(&raw, 80),
            r32(&raw, 136),
            r32(&raw, 156),
            std.mem.readInt(u64, raw[200..208], .little),
            std.mem.readInt(u64, raw[120..128], .little),
            std.mem.readInt(u64, raw[208..216], .little),
            local_port,
            self.await_max_ns / std.time.ns_per_ms,
            self.await_last_ns / std.time.ns_per_ms,
        });
    }

    /// 迭代驱动连接状态机，支持基于管道（Pipelining）的连续请求调度
    pub fn driveLoop(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        drive: while (true) {
            switch (self.state) {
                .sending_request => {
                    while (self.in_flight < self.pipeline) {
                        if (m.measurement_end_ns != 0 and time.nanoTimestamp() >= m.measurement_end_ns) {
                            if (self.in_flight == 0) return;
                            self.state = .reading_response;
                            continue :drive;
                        }
                        if (!session.beginPendingRequest(self, m)) {
                            if (!self.awaiting_rate) {
                                self.awaiting_rate = true;
                                self.await_start_ns = time.nanoTimestamp();
                                m.awaiting_rate_count += 1;
                            }
                            if (self.in_flight > 0) {
                                self.state = .reading_response;
                                continue :drive;
                            }
                            return;
                        }
                        const finished = try self.driveSend(epoll_fd, m);
                        if (!finished) return;
                        session.commitPendingRequest(self, m);
                    }
                    // 兴趣常驻（EPOLLIN|EPOLLOUT，ET）：切到读侧不再 epoll_ctl
                    self.state = .reading_response;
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

                    // 服务端已宣告收链且无在飞请求：先干净重连，别把下一个请求写进必关的连接。
                    // 判据用 in_flight == 0，保证 Pipelining 下等所有在飞响应都完结后才关。
                    if (self.server_requested_close and self.in_flight == 0) {
                        self.cleanup(epoll_fd);
                        try self.startConnect(epoll_fd, m);
                        return;
                    }

                    if (self.in_flight < self.pipeline) {
                        self.state = .sending_request;
                        self.request_sent = 0;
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
        // 同一次事件突发共用取时（窗口判据只需大致同一时刻），省掉每段写一次 clock_gettime
        const now = time.nanoTimestamp();
        while (self.request_sent < self.request_len) {
            const to_send = self.request_len - self.request_sent;
            const ptr = self.request_buf[self.request_sent..].ptr;

            var bytes_written: isize = 0;
            if (self.is_tls and self.ssl != null) {
                const w = c.SSL_write(self.ssl, ptr, @intCast(to_send));
                if (w <= 0) {
                    const err = c.SSL_get_error(self.ssl, w);
                    // EPOLLOUT 已常驻：WANT_WRITE 只需等下一个可写边沿
                    if (err == c.SSL_ERROR_WANT_WRITE) return false;
                    if (session.hasMeasuredInflight(self)) m.recordReadWriteErrorAt(time.nanoTimestamp());
                    self.cleanup(epoll_fd);
                    try self.startConnect(epoll_fd, m);
                    return false;
                }
                bytes_written = w;
            } else {
                const w = c.write(self.fd, ptr, to_send);
                if (w < 0) {
                    const err = std.c._errno().*;
                    // EPOLLOUT 已常驻：EAGAIN 只需等下一个可写边沿
                    if (err == c.EAGAIN or err == c.EWOULDBLOCK) return false;
                    m.recordReadWriteErrorAt(time.nanoTimestamp());
                    self.cleanup(epoll_fd);
                    try self.startConnect(epoll_fd, m);
                    return false;
                }
                bytes_written = w;
            }

            self.request_sent += @intCast(bytes_written);
            m.recordBytesSentAt(@intCast(bytes_written), now);
        }

        return true;
    }

    pub fn driveRead(self: *Http1Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!bool {
        // 同一次事件突发共用取时；错误路径仍用实时时间戳（要精确落在失败时刻）
        const now = time.nanoTimestamp();
        while (true) {
            // 先就地解析已缓冲数据（支持 Pipelining 残留与多次 read 合并）
            if (try response.checkResponseComplete(self, m)) return true;

            if (self.recv_len >= self.recv_buf.len) {
                // 缓冲满：先按需倍增（8KB→…→64KB）；到顶仍未完成才判为
                // 响应头过大或 body 分帧异常（与原 64KB 内联缓冲的判据等价）
                if (self.recv_buf.len < conn_fsm.recv_buf_cap) {
                    self.recv_buf = try conn_fsm.growBuf(self.allocator, self.recv_buf, conn_fsm.recv_buf_cap);
                } else {
                    m.recordReadWriteErrorAt(time.nanoTimestamp());
                    self.cleanup(epoll_fd);
                    try self.startConnect(epoll_fd, m);
                    return false;
                }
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
            m.recordBytesReceivedAt(@intCast(bytes_read), now);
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
            self.driveLoop(epoll_fd, m) catch {
                swallowed.note(.http_drive);
            };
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
            // epoll_fd < 0（deinit 路径）时不做 DEL：对 -1 发起 epoll_ctl 只会换回一次 EBADF
            if (epoll_fd >= 0) _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_DEL, self.fd, null);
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
        self.server_requested_close = false;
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

test "http1: cutoff drains all buffered pipeline responses without new requests" {
    var conn = try Http1Conn.initDefault(std.testing.allocator, 0, "127.0.0.1", 80, null, false, null, "/", "127.0.0.1", 3);
    defer conn.deinit();
    const response_bytes = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok" ** 3;
    @memcpy(conn.recv_buf[0..response_bytes.len], response_bytes);
    conn.recv_len = response_bytes.len;
    conn.state = .sending_request;
    conn.in_flight = 3;
    conn.sample_count = 3;
    for (conn.request_samples) |*sample| sample.* = .{ .start_ns = 1, .measured = true };
    var m = metrics.WorkerMetrics{ .measurement_active = true, .measurement_end_ns = 1, .requests_sent = 3 };
    try conn.driveLoop(-1, &m);
    try std.testing.expectEqual(@as(u64, 3), m.requests_sent);
    try std.testing.expectEqual(@as(u64, 3), m.requests_drained_completed);
    try std.testing.expectEqual(@as(usize, 0), conn.in_flight);
    try std.testing.expectEqual(@as(usize, 0), conn.recv_len);
}

test "http1: H1 startConnect applies backoff gate on closed state" {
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

test "http1: H1 backoff grows across consecutive failures" {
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
