const std = @import("std");
pub const metrics = @import("../stats/metrics.zig");
pub const cli = @import("../cli.zig");
pub const time = @import("../stats/time.zig");
pub const qpack = @import("../proto/qpack.zig");
pub const quic_tls = @import("../proto/quic_client_tls.zig");
pub const address = @import("../proto/address.zig");
pub const zlquic = @import("zlquic");
pub const cp = zlquic.crypto_provider;
pub const ngtcp2_crypto = zlquic.engine.crypto;

pub const c = zlquic.engine.crypto.c;
const linux = std.os.linux;
// 拆分后的子模块：本文件保留 Http3Conn 状态机主体，协议细节按职责分文件。
pub const parser_mod = @import("http3/parser.zig");
pub const slots_mod = @import("http3/slots.zig");
pub const callbacks_mod = @import("http3/callbacks.zig");
// 再导出：保持 engine/http3.zig 对外符号不变（worker.zig 等只认 httpN.zig 门面）。
pub const StreamSlot = slots_mod.StreamSlot;
pub const H3ResponseParser = parser_mod.H3ResponseParser;
// 别名：让被搬代码在父文件里的原调用点一行不改。
const prepareStreamSlot = slots_mod.prepareStreamSlot;
const retireStreamSlot = slots_mod.retireStreamSlot;
const completeStreamSlot = slots_mod.completeStreamSlot;
const clientInitialCallback = callbacks_mod.clientInitialCallback;
const recvCryptoDataCallback = callbacks_mod.recvCryptoDataCallback;
const recvStreamDataCallback = callbacks_mod.recvStreamDataCallback;
const ackedStreamDataOffsetCallback = callbacks_mod.ackedStreamDataOffsetCallback;
const streamCloseCallback = callbacks_mod.streamCloseCallback;
const randCallback = callbacks_mod.randCallback;
const getNewConnectionIdCallback = callbacks_mod.getNewConnectionIdCallback;
const getNewConnectionId2Callback = callbacks_mod.getNewConnectionId2Callback;
const removeConnectionIdCallback = callbacks_mod.removeConnectionIdCallback;
const updateKeyCallback = callbacks_mod.updateKeyCallback;
const getPathChallengeDataCallback = callbacks_mod.getPathChallengeDataCallback;
const getPathChallengeData2Callback = callbacks_mod.getPathChallengeData2Callback;
const recvRetryCallback = callbacks_mod.recvRetryCallback;
const versionNegotiationCallback = callbacks_mod.versionNegotiationCallback;

pub const Http3State = enum {
    idle,
    handshaking,
    active,
    backoff,
    closed,
};

pub const Http3Conn = struct {
    id: usize,
    fd: c_int = -1,
    state: Http3State = .idle,

    target_addr: c.sockaddr_storage,
    target_addr_len: c.socklen_t,
    local_sa: c.sockaddr_storage = undefined,
    local_sa_len: c.socklen_t = @sizeOf(c.sockaddr_in),
    remote_sa: c.sockaddr_storage = undefined,
    bind_ip: ?[]const u8 = null,
    host: []const u8,
    path: []const u8,

    conn: ?*c.ngtcp2_conn = null,
    dcid: c.ngtcp2_cid = undefined,
    scid: c.ngtcp2_cid = undefined,
    path_info: c.ngtcp2_path = undefined,
    callbacks: c.ngtcp2_callbacks = undefined,

    tls: quic_tls.QuicClientTls,
    crypto_prov: *cp.DefaultCryptoProvider,

    max_streams: usize,
    next_stream_id: i64 = 0,
    active_stream_count: usize = 0,
    stream_slots: []StreamSlot,
    awaiting_rate: bool = false,
    // fillStreams 批处理暂存：sendmmsg 成功才提交 active/requests_sent，失败回滚流（P0-4）
    fill_pend_sid: [16]i64 = undefined,
    fill_pend_slot: [16]?*StreamSlot = undefined,
    fill_pend_sched: [16]u64 = undefined,
    fill_pend_first: [16]bool = undefined,

    // 复用的 msghdr/iovec 表：mmsghdr 的 hdr 字段（name/namelen/flags）只需
    // 初始化一次，避免每轮 fillStreams/driveSend/driveRead 都清零 16x64B
    // （perf 实测 compiler_rt.memset 占压测进程 4.3% CPU）。
    send_iovs: [16]std.posix.iovec = undefined,
    send_msgs: [16]linux.mmsghdr = undefined,
    recv_iovs: [16]std.posix.iovec = undefined,
    recv_msgs: [16]linux.mmsghdr = undefined,
    /// 流槽查找的环形起点：流完成顺序接近槽位顺序，命中通常只需 1 次比较
    /// （全量线性扫描在 -s100 时每个入站包都要比较 100 次）。
    slot_hint: usize = 0,
    /// 已发出首包、但请求字节还没写完的槽位数；worker 用它决定是否继续
    /// fillStreams —— 只看 active_stream_count 会让续传永远得不到调度。
    resume_pending: usize = 0,

    qpack_req_buf: [2048]u8 = undefined,
    qpack_req_len: usize = 0,
    // 预组装的完整请求流字节：HEADERS 帧 + DATA 帧（含 body），全部流共享
    req_stream: []u8 = &.{},
    req_stream_len: usize = 0,
    data: ?[]const u8 = null,

    metrics: ?*metrics.WorkerMetrics = null,
    // 服务端握手飞行数据缓冲（EE+Cert+CV+Finished），动态增长防大证书链溢出
    hs_flight: std.ArrayListUnmanaged(u8) = .empty,

    hs_start_ns: u64 = 0,
    hs_done: bool = false,
    control_streams_opened: bool = false,
    // 连接级指数退避与超时检测
    reconnect_attempts: u32 = 0,
    next_retry_ns: u64 = 0,
    last_activity_ns: u64 = 0,

    allocator: std.mem.Allocator,

    pub fn init(
        allocator: std.mem.Allocator,
        id: usize,
        target_ip: []const u8,
        port: u16,
        bind_ip: ?[]const u8,
        path: []const u8,
        host: []const u8,
        max_streams: usize,
        method: []const u8,
        headers: []const []const u8,
        data: ?[]const u8,
    ) !Http3Conn {
        // 双栈解析：IPv4/IPv6 字面量统一转 sockaddr_storage（fail-closed）
        const parsed = address.parseIpLiteral(target_ip, port) orelse return error.InvalidTargetIp;

        const prov = try cp.DefaultCryptoProvider.create(allocator);
        ngtcp2_crypto.setCryptoProvider(prov.provider());

        var conn = Http3Conn{
            .id = id,
            // address.zig 与 http3 分属不同 @cImport 块，C struct 类型不互通：按真实长度做字节级拷贝
            .target_addr = blk: {
                var storage: c.sockaddr_storage = std.mem.zeroes(c.sockaddr_storage);
                const nbytes: usize = @intCast(parsed.len);
                @memcpy(std.mem.asBytes(&storage)[0..nbytes], std.mem.asBytes(&parsed.sa)[0..nbytes]);
                break :blk storage;
            },
            .target_addr_len = parsed.len,
            .bind_ip = bind_ip,
            .host = host,
            .path = path,
            .max_streams = @max(1, max_streams),
            .stream_slots = try allocator.alloc(StreamSlot, @max(1, max_streams)),
            .tls = quic_tls.QuicClientTls.init(),
            .crypto_prov = prov,
            .allocator = allocator,
            .data = data,
        };

        for (conn.stream_slots) |*s| {
            s.* = .{};
        }
        conn.send_msgs = std.mem.zeroes([16]linux.mmsghdr);
        conn.recv_msgs = std.mem.zeroes([16]linux.mmsghdr);

        // 预生成标准请求的 QPACK 头块
        const data_len = if (data) |d| d.len else 0;
        conn.qpack_req_len = try qpack.Qpack.encodeRequest(
            &conn.qpack_req_buf,
            method,
            host,
            path,
            headers,
            data_len,
        );

        // 预组装完整请求流字节（HEADERS 帧 + DATA 帧 + body），所有流共享一份
        {
            var rs: std.ArrayListUnmanaged(u8) = .empty;
            errdefer rs.deinit(allocator);
            // HEADERS 帧：Type=0x01 + VarInt Length + QPACK 头块
            try rs.append(allocator, 0x01);
            const qpack_len = conn.qpack_req_len;
            if (qpack_len < 64) {
                try rs.append(allocator, @intCast(qpack_len));
            } else if (qpack_len < 16384) {
                try rs.append(allocator, @intCast(0x40 | ((qpack_len >> 8) & 0x3F)));
                try rs.append(allocator, @intCast(qpack_len & 0xFF));
            } else {
                try rs.append(allocator, @intCast(0x80 | ((qpack_len >> 24) & 0x3F)));
                try rs.append(allocator, @intCast((qpack_len >> 16) & 0xFF));
                try rs.append(allocator, @intCast((qpack_len >> 8) & 0xFF));
                try rs.append(allocator, @intCast(qpack_len & 0xFF));
            }
            try rs.appendSlice(allocator, conn.qpack_req_buf[0..qpack_len]);
            // DATA 帧：Type=0x00 + VarInt Length + body
            if (data) |d| {
                try rs.append(allocator, 0x00);
                if (d.len < 64) {
                    try rs.append(allocator, @intCast(d.len));
                } else if (d.len < 16384) {
                    try rs.append(allocator, @intCast(0x40 | ((d.len >> 8) & 0x3F)));
                    try rs.append(allocator, @intCast(d.len & 0xFF));
                } else {
                    try rs.append(allocator, @intCast(0x80 | ((d.len >> 24) & 0x3F)));
                    try rs.append(allocator, @intCast((d.len >> 16) & 0xFF));
                    try rs.append(allocator, @intCast((d.len >> 8) & 0xFF));
                    try rs.append(allocator, @intCast(d.len & 0xFF));
                }
                try rs.appendSlice(allocator, d);
            }
            conn.req_stream = try rs.toOwnedSlice(allocator);
            conn.req_stream_len = conn.req_stream.len;
        }

        return conn;
    }

    pub fn initDefault(
        allocator: std.mem.Allocator,
        id: usize,
        target_ip: []const u8,
        port: u16,
        bind_ip: ?[]const u8,
        path: []const u8,
        host: []const u8,
        max_streams: usize,
    ) !Http3Conn {
        return init(allocator, id, target_ip, port, bind_ip, path, host, max_streams, "GET", &.{}, null);
    }

    pub fn deinit(self: *Http3Conn) void {
        if (self.conn) |cn| {
            c.ngtcp2_conn_del(cn);
            self.conn = null;
        }
        self.hs_flight.deinit(self.allocator);
        if (self.req_stream.len > 0) self.allocator.free(self.req_stream);
        self.crypto_prov.destroy();
        self.allocator.free(self.stream_slots);
    }

    pub fn startConnect(self: *Http3Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        self.metrics = m;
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

        const sock = c.socket(self.target_addr.ss_family, c.SOCK_DGRAM | c.SOCK_NONBLOCK, 0);
        if (sock < 0) {
            m.recordConnectErrorAt(time.nanoTimestamp());
            self.scheduleReconnect(epoll_fd);
            return;
        }
        self.fd = sock;

        const one: c_int = 1;
        _ = c.setsockopt(self.fd, c.SOL_SOCKET, c.SO_REUSEADDR, &one, @sizeOf(c_int));
        const buf_size: c_int = 16 * 1024 * 1024;
        _ = c.setsockopt(self.fd, c.SOL_SOCKET, c.SO_RCVBUF, &buf_size, @sizeOf(c_int));
        _ = c.setsockopt(self.fd, c.SOL_SOCKET, c.SO_SNDBUF, &buf_size, @sizeOf(c_int));

        if (self.bind_ip) |bip| {
            // 绑定地址族必须与目标一致，不一致视为配置错误 fail-closed
            const b = address.parseBindLiteral(bip) orelse return error.InvalidBindIp;
            if (b.sa.ss_family != self.target_addr.ss_family) return error.InvalidBindIp;
            if (self.target_addr.ss_family == c.AF_INET) {
                // IP_BIND_ADDRESS_NO_PORT (Linux 4.2+): 延迟本地端口分配（仅 IPv4 语义）
                _ = c.setsockopt(self.fd, c.IPPROTO_IP, 24, &one, @sizeOf(c_int));
            }
            _ = c.bind(self.fd, @ptrCast(&b.sa), b.len);
        }

        // UDP connect 绑定对端，提升收发包内核性能并统一通过 write/read 或 send/recv
        if (c.connect(self.fd, @ptrCast(&self.target_addr), self.target_addr_len) < 0) {
            m.recordConnectErrorAt(time.nanoTimestamp());
            self.scheduleReconnect(epoll_fd);
            return;
        }

        // 获取内核分配的本地地址（UDP connect 后可用），长度随实际地址族
        var local_len: c.socklen_t = @sizeOf(c.sockaddr_storage);
        if (c.getsockname(self.fd, @ptrCast(&self.local_sa), &local_len) == 0) {
            self.local_sa_len = local_len;
        }

        // 注册到 epoll (Edge-Triggered)
        var ev = c.epoll_event{
            .events = c.EPOLLIN | c.EPOLLOUT | c.EPOLLERR | c.EPOLLHUP | c.EPOLLET,
            .data = .{ .u64 = @as(u64, @intCast(self.id)) },
        };
        if (c.epoll_ctl(epoll_fd, c.EPOLL_CTL_ADD, self.fd, &ev) < 0) {
            m.recordConnectErrorAt(time.nanoTimestamp());
            self.scheduleReconnect(epoll_fd);
            return;
        }

        // 初始化 ngtcp2 客户端实例
        try self.initNgtcp2Client(m);

        self.hs_start_ns = time.nanoTimestamp();
        self.hs_done = false;
        self.last_activity_ns = self.hs_start_ns;
        self.state = .handshaking;

        // 触发发送 Client Initial 包
        try self.driveSend(epoll_fd, m);
    }

    fn initNgtcp2Client(self: *Http3Conn, m: *metrics.WorkerMetrics) !void {
        _ = m;
        // 1. 初始化 Connection ID (8 字节随机)
        self.dcid.datalen = 8;
        quic_tls.fillRandom(self.dcid.data[0..8]);
        self.scid.datalen = 8;
        quic_tls.fillRandom(self.scid.data[0..8]);

        // 2. 初始化网络路径（local_sa 已由 startConnect 中 getsockname 填充，不再清零）
        @memset(std.mem.asBytes(&self.remote_sa), 0);
        self.remote_sa = self.target_addr;

        self.path_info = .{
            .local = .{
                .addr = @ptrCast(&self.local_sa),
                .addrlen = self.local_sa_len,
            },
            .remote = .{
                .addr = @ptrCast(&self.remote_sa),
                .addrlen = self.target_addr_len,
            },
            .user_data = null,
        };

        // 3. 回调函数配置
        @memset(std.mem.asBytes(&self.callbacks), 0);
        self.callbacks.client_initial = clientInitialCallback;
        self.callbacks.recv_crypto_data = recvCryptoDataCallback;
        self.callbacks.encrypt = ngtcp2_crypto.encryptCallback;
        self.callbacks.decrypt = ngtcp2_crypto.decryptCallback;
        self.callbacks.hp_mask = ngtcp2_crypto.hpMaskCallback;
        self.callbacks.recv_stream_data = recvStreamDataCallback;
        self.callbacks.acked_stream_data_offset = ackedStreamDataOffsetCallback;
        self.callbacks.stream_close = streamCloseCallback;
        self.callbacks.rand = randCallback;
        self.callbacks.get_new_connection_id = getNewConnectionIdCallback;
        self.callbacks.get_new_connection_id2 = getNewConnectionId2Callback;
        self.callbacks.remove_connection_id = removeConnectionIdCallback;
        self.callbacks.update_key = updateKeyCallback;
        self.callbacks.delete_crypto_aead_ctx = ngtcp2_crypto.deleteCryptoAeadCtxCallback;
        self.callbacks.delete_crypto_cipher_ctx = ngtcp2_crypto.deleteCryptoCipherCtxCallback;
        self.callbacks.get_path_challenge_data = getPathChallengeDataCallback;
        self.callbacks.get_path_challenge_data2 = getPathChallengeData2Callback;
        self.callbacks.recv_retry = recvRetryCallback;
        self.callbacks.version_negotiation = versionNegotiationCallback;

        // 4. 配置与参数
        var settings: c.ngtcp2_settings = undefined;
        var params: c.ngtcp2_transport_params = undefined;
        c.ngtcp2_settings_default_versioned(c.NGTCP2_SETTINGS_VERSION, &settings);
        c.ngtcp2_transport_params_default_versioned(c.NGTCP2_TRANSPORT_PARAMS_VERSION, &params);
        settings.initial_ts = time.nanoTimestamp();
        settings.handshake_timeout = 5 * 1_000_000_000;

        params.initial_max_streams_bidi = 262144;
        params.initial_max_streams_uni = 262144;
        params.initial_max_stream_data_bidi_local = 32 * 1024 * 1024;
        params.initial_max_stream_data_bidi_remote = 32 * 1024 * 1024;
        params.initial_max_stream_data_uni = 32 * 1024 * 1024;
        params.initial_max_data = 1024 * 1024 * 1024;
        params.max_idle_timeout = 30 * 1_000_000_000;
        params.active_connection_id_limit = 4;
        params.max_datagram_frame_size = 1500;
        params.initial_scid = self.scid;

        var pconn: ?*c.ngtcp2_conn = null;
        const rv = c.ngtcp2_conn_client_new_versioned(
            &pconn,
            &self.dcid,
            &self.scid,
            &self.path_info,
            c.NGTCP2_PROTO_VER_V1,
            c.NGTCP2_CALLBACKS_VERSION,
            &self.callbacks,
            c.NGTCP2_SETTINGS_VERSION,
            &settings,
            c.NGTCP2_TRANSPORT_PARAMS_VERSION,
            &params,
            null,
            self,
        );
        if (rv != 0 or pconn == null) {
            return error.Ngtcp2ClientNewFailed;
        }
        self.conn = pconn.?;
    }

    /// 开启 HTTP/3 控制流与 QPACK 单向流 (RFC 9114 §6.2)，三包合并为一次 sendmmsg
    fn openControlStreams(self: *Http3Conn) void {
        if (self.control_streams_opened or self.conn == null) return;
        self.control_streams_opened = true;

        const payloads = [_][]const u8{
            &[_]u8{ 0x00, 0x04, 0x00 }, // Control Stream + SETTINGS(len 0)
            &[_]u8{0x02}, // QPACK Encoder
            &[_]u8{0x03}, // QPACK Decoder
        };

        var pkt_bufs: [3][1500]u8 = undefined;
        var iovs: [3]std.posix.iovec = undefined;
        var msgs: [3]linux.mmsghdr = std.mem.zeroes([3]linux.mmsghdr);
        var count: usize = 0;
        const now = time.nanoTimestamp();

        for (payloads) |pl| {
            var stream_id: i64 = -1;
            if (c.ngtcp2_conn_open_uni_stream(self.conn.?, &stream_id, null) != 0) continue;
            var vec = c.ngtcp2_vec{ .base = @constCast(pl.ptr), .len = pl.len };
            var pdatalen: c.ngtcp2_ssize = 0;
            const nwrite = c.ngtcp2_conn_writev_stream_versioned(
                self.conn.?,
                &self.path_info,
                c.NGTCP2_PKT_INFO_VERSION,
                null,
                &pkt_bufs[count],
                pkt_bufs[count].len,
                &pdatalen,
                c.NGTCP2_WRITE_STREAM_FLAG_NONE,
                stream_id,
                &vec,
                1,
                now,
            );
            if (nwrite <= 0 or pdatalen <= 0) continue;
            iovs[count].base = &pkt_bufs[count];
            iovs[count].len = @intCast(nwrite);
            msgs[count].hdr.iov = @ptrCast(&iovs[count]);
            msgs[count].hdr.iovlen = 1;
            count += 1;
        }

        if (count > 0) {
            const sent = linux.sendmmsg(self.fd, &msgs, @intCast(count), 0);
            if (linux.errno(sent) == .SUCCESS) {
                if (self.metrics) |m| {
                    var i: usize = 0;
                    while (i < sent) : (i += 1) {
                        m.recordBytesSentAt(@intCast(msgs[i].len), time.nanoTimestamp());
                    }
                }
            }
        }
        _ = c.ngtcp2_conn_update_pkt_tx_time(self.conn.?, now);
    }

    /// 发射 HTTP/3 请求流，填充在途并发槽位。
    ///
    /// ngtcp2 writev_stream 的三态语义必须严格区分：
    ///   nwrite < 0  -> 错误；
    ///   nwrite == 0 -> 连接级出不了包（cwnd 满 / 拥塞），此时只能原地等下一轮；
    ///   nwrite > 0  -> 有包要发。pdatalen 可能为 0（ACK-only / PTO probe /
    ///                  PATH_CHALLENGE 等非流数据包），这类包必须照发，否则
    ///                  对端缺 ACK 会触发无谓重传。
    ///
    /// 旧实现把 `pdatalen <= 0` 与 `nwrite <= 0` 混为一谈，并在首包未发出时
    /// shutdown 流：既丢掉了已生成的控制包，又退掉令牌、制造 RESET_STREAM，
    /// 外层 for 随即去开下一条新流，形成 open/reset 风暴（实测 -s50 掉到
    /// 155 QPS、-s100 掉到 73 QPS，同配置抖动达 8 倍）。
    ///
    /// 现在的规则：cwnd 满时保留槽位与令牌，绝不 shutdown。首包未发出的流
    /// 留在槽位里，下一轮从 offered=0 重试；首包已发出的流续传剩余字节。
    pub fn fillStreams(self: *Http3Conn, m: *metrics.WorkerMetrics) void {
        if (self.state != .active or self.conn == null) return;
        self.openControlStreams();

        const now = time.nanoTimestamp();
        if (m.measurement_end_ns != 0 and now >= m.measurement_end_ns) return;

        const req_len = self.req_stream_len;
        const BATCH_SIZE = 16;
        var pkt_bufs: [BATCH_SIZE][1500]u8 = undefined;
        var batch_count: usize = 0;

        stream_loop: for (self.stream_slots) |*slot| {
            const is_resume = slot.active and slot.offered < req_len;
            if (slot.active and !is_resume) continue;
            if (!slot.active) {
                if (self.active_stream_count >= self.max_streams) break;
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
                var stream_id: i64 = -1;
                if (c.ngtcp2_conn_open_bidi_stream(self.conn.?, &stream_id, null) != 0) {
                    m.refundRequestTokens(1);
                    break;
                }
                // 先置槽位以绑定 ngtcp2 回调；metric 提交延后到首包 sendmmsg 成功
                slot.stream_id = stream_id;
                slot.active = true;
                slot.measured = false;
                slot.start_ns = now;
                slot.sched_ns = m.last_acquired_sched_ns;
                slot.recv_offset = 0;
                slot.offered = 0;
                slot.response.deinit(self.allocator);
                slot.response = .{};
                self.active_stream_count += 1;
            }

            // 循环 writev_stream 生成该流剩余请求字节的包
            while (slot.offered < req_len) {
                if (batch_count >= BATCH_SIZE) {
                    self.flushRequestBatch(m, batch_count);
                    batch_count = 0;
                    if (m.measurement_end_ns != 0 and time.nanoTimestamp() >= m.measurement_end_ns) break :stream_loop;
                }
                var vecs: [1]c.ngtcp2_vec = undefined;
                vecs[0] = c.ngtcp2_vec{
                    .base = @constCast(self.req_stream.ptr + slot.offered),
                    .len = req_len - slot.offered,
                };
                var pdatalen: c.ngtcp2_ssize = 0;
                const nwrite = c.ngtcp2_conn_writev_stream_versioned(
                    self.conn.?,
                    &self.path_info,
                    c.NGTCP2_PKT_INFO_VERSION,
                    null,
                    &pkt_bufs[batch_count],
                    pkt_bufs[batch_count].len,
                    &pdatalen,
                    c.NGTCP2_WRITE_STREAM_FLAG_FIN,
                    slot.stream_id,
                    &vecs,
                    1,
                    now,
                );

                if (nwrite < 0) {
                    // 协议/内部错误：交给 maintain() 的超时检测重建连接
                    m.recordReadWriteErrorAt(time.nanoTimestamp());
                    break :stream_loop;
                }
                if (nwrite == 0) {
                    // 连接级无法出包（cwnd 满 / 拥塞）：保留槽位与令牌，下一轮续发
                    break :stream_loop;
                }

                const carries_data = pdatalen > 0;
                const is_first_data_packet = carries_data and slot.offered == 0;
                if (carries_data) slot.offered += @intCast(pdatalen);

                self.send_iovs[batch_count].base = &pkt_bufs[batch_count];
                self.send_iovs[batch_count].len = @intCast(nwrite);
                self.send_msgs[batch_count].hdr.iov = @ptrCast(&self.send_iovs[batch_count]);
                self.send_msgs[batch_count].hdr.iovlen = 1;
                self.send_msgs[batch_count].len = 0;
                self.fill_pend_sid[batch_count] = slot.stream_id;
                self.fill_pend_slot[batch_count] = slot;
                self.fill_pend_sched[batch_count] = slot.sched_ns;
                self.fill_pend_first[batch_count] = is_first_data_packet;
                batch_count += 1;

                if (!carries_data) break; // 控制包：该流数据暂不可发，等下一轮
                if (slot.offered >= req_len) break; // FIN 已随末包发出
            }
        }

        if (batch_count > 0) {
            self.flushRequestBatch(m, batch_count);
        }
        _ = c.ngtcp2_conn_update_pkt_tx_time(self.conn.?, now);

        // 续传待办计数：worker 只看 active_stream_count 会漏掉"槽位满但流没写完"
        var pending: usize = 0;
        for (self.stream_slots) |*slot| {
            if (slot.active and slot.offered > 0 and slot.offered < req_len) pending += 1;
        }
        self.resume_pending = pending;
    }

    /// 提交一批已由 writev_stream 生成的数据包。
    ///
    /// sendmmsg 部分成功时不做任何回滚：ngtcp2 已把这些包计入 in-flight，
    /// PTO 会重传；槽位保持 active 且 offered 已推进，下一轮 fillStreams
    /// 续发剩余字节。绝不能 shutdown —— 那正是 open/reset 风暴的根因。
    fn flushRequestBatch(self: *Http3Conn, m: *metrics.WorkerMetrics, count: usize) void {
        if (count == 0) return;
        const sent_at = time.nanoTimestamp();
        const counted = m.isMeasurementOpenAt(sent_at);

        const sent_raw = linux.sendmmsg(self.fd, &self.send_msgs, @intCast(count), 0);
        var ok: usize = 0;
        if (linux.errno(sent_raw) == .SUCCESS) ok = @intCast(sent_raw);
        if (ok > count) ok = count;

        var i: usize = 0;
        while (i < ok) : (i += 1) {
            if (self.fill_pend_first[i]) {
                if (self.fill_pend_slot[i]) |slot| {
                    slot.start_ns = sent_at;
                    slot.measured = counted;
                    if (slot.measured) m.requests_sent += 1;
                }
            }
            if (counted) m.bytes_sent += @intCast(self.send_msgs[i].len);
        }
    }

    /// 按 stream_id 定位槽位。用环形起点而非全量扫描：流完成顺序接近槽位
    /// 顺序，命中通常只需 1 次比较（全量扫描在 -s100 时每个入站包比 100 次）。
    /// 跨文件调用：http3/callbacks.zig 的 recv_stream_data / stream_close 回调需要定位槽位。
    pub fn findSlot(self: *Http3Conn, stream_id: i64) ?*StreamSlot {
        const n = self.stream_slots.len;
        if (n == 0) return null;
        const start = self.slot_hint % n;
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const idx = if (start + k < n) start + k else start + k - n;
            const slot = &self.stream_slots[idx];
            if (slot.active and slot.stream_id == stream_id) {
                self.slot_hint = idx;
                return slot;
            }
        }
        return null;
    }

    pub fn isExpiryDue(self: *const Http3Conn, now: u64) bool {
        if (self.conn) |cn| {
            return c.ngtcp2_conn_get_expiry(cn) <= now;
        }
        return false;
    }

    pub fn driveSend(self: *Http3Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        _ = epoll_fd;
        if (self.conn == null) return;

        // 处理 ngtcp2 定时器到期（PTO/loss detection 等）
        const expiry = c.ngtcp2_conn_get_expiry(self.conn.?);
        var now = time.nanoTimestamp();
        if (expiry <= now) {
            _ = c.ngtcp2_conn_handle_expiry(self.conn.?, now);
            now = time.nanoTimestamp();
        }

        const BATCH_SIZE = 16;
        var pkt_bufs: [BATCH_SIZE][1500]u8 = undefined;

        while (true) {
            var count: usize = 0;
            while (count < BATCH_SIZE) {
                const nwrite = c.ngtcp2_conn_write_pkt_versioned(
                    self.conn.?,
                    &self.path_info,
                    c.NGTCP2_PKT_INFO_VERSION,
                    null,
                    &pkt_bufs[count],
                    pkt_bufs[count].len,
                    now,
                );
                if (nwrite <= 0) break;

                self.send_iovs[count].base = &pkt_bufs[count];
                self.send_iovs[count].len = @intCast(nwrite);
                self.send_msgs[count].hdr.iov = @ptrCast(&self.send_iovs[count]);
                self.send_msgs[count].hdr.iovlen = 1;
                self.send_msgs[count].len = 0;
                count += 1;
            }

            if (count == 0) break;

            const sent = linux.sendmmsg(self.fd, &self.send_msgs, @intCast(count), 0);
            const err = linux.errno(sent);
            if (err != .SUCCESS) {
                if (err == .AGAIN) break;
                m.recordReadWriteErrorAt(time.nanoTimestamp());
                break;
            }

            // 每批只取一次时间戳：原来每包一次 clock_gettime 是纯热路径浪费
            if (m.isMeasurementOpenAt(time.nanoTimestamp())) {
                for (0..sent) |i| m.bytes_sent += @intCast(self.send_msgs[i].len);
            }

            if (sent < count) break;
        }
    }

    pub fn driveRead(self: *Http3Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        if (self.conn == null) return;

        const BATCH_SIZE = 16;
        var recv_bufs: [BATCH_SIZE][2048]u8 = undefined;

        for (0..BATCH_SIZE) |i| {
            self.recv_iovs[i].base = &recv_bufs[i];
            self.recv_iovs[i].len = recv_bufs[i].len;
            self.recv_msgs[i].hdr.iov = @ptrCast(&self.recv_iovs[i]);
            self.recv_msgs[i].hdr.iovlen = 1;
            self.recv_msgs[i].len = 0;
        }

        var now: u64 = 0;
        var have_now = false;
        while (true) {
            const nrecvd = linux.recvmmsg(self.fd, &self.recv_msgs, BATCH_SIZE, linux.MSG.DONTWAIT, null);
            const err = linux.errno(nrecvd);
            if (err != .SUCCESS) {
                if (err == .AGAIN) break;
                m.recordReadWriteErrorAt(time.nanoTimestamp());
                break;
            } else if (nrecvd == 0) {
                break;
            }

            if (!have_now) {
                now = time.nanoTimestamp();
                have_now = true;
            }
            const counted = m.isMeasurementOpenAt(now);
            for (0..nrecvd) |i| {
                const r = self.recv_msgs[i].len;
                if (r > 0) {
                    if (counted) m.bytes_received += @intCast(r);
                    const rv = c.ngtcp2_conn_read_pkt(
                        self.conn.?,
                        &self.path_info,
                        null,
                        &recv_bufs[i],
                        r,
                        now,
                    );
                    if (rv < 0) {
                        // QUIC 协议/解密致命错误：拆除并重连，避免连接进入破损态继续发包
                        if (self.state == .handshaking) {
                            m.recordConnectErrorAt(time.nanoTimestamp());
                        } else {
                            m.recordReadWriteErrorAt(time.nanoTimestamp());
                        }
                        self.cleanup(epoll_fd);
                        try self.startConnect(epoll_fd, m);
                        return;
                    }
                }
            }

            if (nrecvd < BATCH_SIZE) break;
        }

        // 如果握手完成，将状态提升为 .active
        if (self.state == .handshaking and c.ngtcp2_conn_get_handshake_completed(self.conn.?) != 0) {
            self.state = .active;
            if (!self.hs_done) {
                self.hs_done = true;
                self.reconnect_attempts = 0; // 握手成功，清零退避计数
                if (self.metrics) |m_val| {
                    const now_hs = time.nanoTimestamp();
                    m_val.recordHandshakeAt(now_hs - self.hs_start_ns, now_hs);
                }
            }
        }

        // 尝试发送握手响应或数据包
        try self.driveSend(epoll_fd, m);

        // 如果连接已激活，继续补充流
        if (self.state == .active) {
            self.fillStreams(m);
            try self.driveSend(epoll_fd, m);
        }
    }

    /// 空闲时由 Worker 调用，retry 因限速挂起的流填充
    pub fn tick(self: *Http3Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) void {
        if (self.awaiting_rate and self.state == .active and self.conn != null) {
            self.fillStreams(m);
            self.driveSend(epoll_fd, m) catch {};
        }
    }

    fn scheduleReconnect(self: *Http3Conn, epoll_fd: c_int) void {
        self.cleanup(epoll_fd);
        self.reconnect_attempts += 1;
        const now = time.nanoTimestamp();
        const shift: u6 = @intCast(@min(self.reconnect_attempts, @as(u32, 6)));
        self.next_retry_ns = now + @min(@as(u64, 100_000_000) << shift, 5_000_000_000);
        self.state = .backoff;
    }

    pub fn maintain(self: *Http3Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics, now: u64, timeout_ns: u64) void {
        switch (self.state) {
            .backoff => {
                if (now >= self.next_retry_ns) {
                    self.startConnect(epoll_fd, m) catch {};
                }
            },
            .handshaking, .active => {
                const expecting = self.state == .handshaking or
                    (self.state == .active and self.active_stream_count > 0);
                if (expecting and self.last_activity_ns != 0 and now - self.last_activity_ns > timeout_ns) {
                    m.recordTimeoutErrorAt(time.nanoTimestamp());
                    self.scheduleReconnect(epoll_fd);
                }
            },
            else => {},
        }
    }

    pub fn handleEvent(self: *Http3Conn, epoll_fd: c_int, events: u32, m: *metrics.WorkerMetrics) anyerror!void {
        self.last_activity_ns = time.nanoTimestamp();
        self.metrics = m;
        if ((events & (c.EPOLLERR | c.EPOLLHUP)) != 0) {
            if (self.state == .handshaking) {
                m.recordConnectErrorAt(time.nanoTimestamp());
            } else {
                m.recordReadWriteErrorAt(time.nanoTimestamp());
            }
            self.cleanup(epoll_fd);
            try self.startConnect(epoll_fd, m);
            return;
        }

        if ((events & c.EPOLLIN) != 0) {
            try self.driveRead(epoll_fd, m);
        }
        if ((events & c.EPOLLOUT) != 0) {
            if (self.state == .active) {
                self.fillStreams(m);
            }
            try self.driveSend(epoll_fd, m);
        }
    }

    pub fn completeStream(self: *Http3Conn, stream_id: i64, status: u16, m: *metrics.WorkerMetrics) void {
        if ((stream_id & 0x03) != 0) return;
        const slot = self.findSlot(stream_id) orelse return;
        const now = time.nanoTimestamp();
        if (completeStreamSlot(slot, status, now, m, self.allocator)) self.active_stream_count -= 1;
    }

    pub fn cleanup(self: *Http3Conn, epoll_fd: c_int) void {
        if (self.metrics) |m| {
            const now = time.nanoTimestamp();
            for (self.stream_slots) |*slot| {
                if (slot.active and slot.measured) m.recordFailureAt(now - slot.start_ns, now);
            }
        }
        if (self.fd >= 0) {
            _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_DEL, self.fd, null);
            _ = c.close(self.fd);
            self.fd = -1;
        }
        if (self.conn) |cn| {
            c.ngtcp2_conn_del(cn);
            self.conn = null;
        }
        self.state = .closed;
        self.active_stream_count = 0;
        self.control_streams_opened = false;
        self.hs_flight.clearRetainingCapacity();
        self.last_activity_ns = 0;
        for (self.stream_slots) |*slot| {
            retireStreamSlot(slot, self.allocator);
        }
    }
};
