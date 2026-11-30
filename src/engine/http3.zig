const std = @import("std");
pub const metrics = @import("../stats/metrics.zig");
pub const cli = @import("../cli.zig");
pub const time = @import("../stats/time.zig");
pub const qpack = @import("../proto/qpack.zig");
pub const qpack_dyn = @import("../proto/qpack_dyn.zig");
pub const quic_tls = @import("../proto/quic_client_tls.zig");
pub const address = @import("../proto/address.zig");
const conn_fsm = @import("conn_fsm.zig");
pub const zlquic = @import("zlquic");
pub const cp = zlquic.crypto_provider;
pub const ngtcp2_crypto = zlquic.engine.crypto;

// 防御性引用：zlquic 在 hybrid 模式下编译 log_helper.c，该 C 代码依赖 engine.zig 的导出符号 zlquic_ngtcp2_log_sink。
// 此处强制引用避免 Zig 惰性分析裁剪导致链接失败。
comptime {
    if (@hasDecl(zlquic.engine.ngtcp2, "zlquic_ngtcp2_log_sink")) {
        _ = &zlquic.engine.ngtcp2.zlquic_ngtcp2_log_sink;
    }
}

pub const c = zlquic.engine.crypto.c;
const linux = std.os.linux;
// 拆分后的子模块：本文件保留 Http3Conn 状态机主体，协议细节按职责分文件。
pub const parser_mod = @import("http3/parser.zig");
pub const slots_mod = @import("http3/slots.zig");
pub const callbacks_mod = @import("http3/callbacks.zig");
const quic_setup = @import("http3/quic_setup.zig");
const handshake_diag = @import("http3/handshake_diag.zig");
const swallowed = @import("../swallowed.zig");
// 建链装配两块逻辑迁出后，父文件按原名私有绑定，调用点写法不变可寻址。
const initNgtcp2Client = quic_setup.initNgtcp2Client;
const openControlStreams = quic_setup.openControlStreams;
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

/// DefaultCryptoProvider 只持有 allocator、不含连接状态（AEAD/HP 上下文各连接独立
/// 分配），因此进程内共享一个实例：省掉每连接一次堆分配，也避免每个连接都去覆写
/// ngtcp2_crypto 的全局 provider 指针。进程退出不回收（单例，随进程消失）。
/// 自旋锁：Zig 0.16 的 std.Thread.Mutex 已移除（异步锁需要 Io 实例），而这里只在建链
/// 期用一次、临界区是「一个堆分配」，用 std.atomic.Mutex 自旋最省事（与 data plane
/// 禁锁的约束无关：它不在任何网络热路径上）。
var shared_prov_lock: std.atomic.Mutex = .unlocked;
var shared_prov: ?*cp.DefaultCryptoProvider = null;

fn sharedCryptoProvider() !*cp.DefaultCryptoProvider {
    while (!shared_prov_lock.tryLock()) std.Thread.yield() catch { swallowed.note(.thread_yield); };
    defer shared_prov_lock.unlock();
    if (shared_prov == null) {
        const p = try cp.DefaultCryptoProvider.create(std.heap.c_allocator);
        shared_prov = p;
    }
    return shared_prov.?;
}

pub const PendingPacket = struct {
    bytes: [1500]u8 = undefined,
    len: usize = 0,
    first_slot: ?*StreamSlot = null,
    stream_id: i64 = -1,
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
    verify_tls: bool = false,
    path: []const u8,

    /// 内核 socket 收发缓冲（0 = 协议默认 4MB）。由 worker 按 --sock-buf 注入。
    sock_buf_bytes: c_int = 0,
    conn: ?*c.ngtcp2_conn = null,
    dcid: c.ngtcp2_cid = undefined,
    scid: c.ngtcp2_cid = undefined,
    path_info: c.ngtcp2_path = undefined,
    callbacks: c.ngtcp2_callbacks = undefined,

    tls: quic_tls.QuicClientTls,
    crypto_prov: *cp.DefaultCryptoProvider,

    active_stream_count: usize = 0,
    stream_slots: []StreamSlot,
    // 空闲槽和仍需写请求字节的流都置位，按槽索引顺序调度。
    ready_slots: std.DynamicBitSetUnmanaged,
    ready_count: usize,
    awaiting_rate: bool = false,
    // The worker owns the connection. Mutating ngtcp2 invalidates its deadline.
    expiry_ns: ?u64 = null,
    // 复用的 msghdr/iovec 表：mmsghdr 的 hdr 字段（name/namelen/flags）只需
    // 初始化一次，避免每轮 fillStreams/driveSend/driveRead 都清零 16x64B
    // （perf 实测 compiler_rt.memset 占压测进程 4.3% CPU）。
    send_iovs: [16]std.posix.iovec = undefined,
    send_msgs: [16]linux.mmsghdr = undefined,
    recv_iovs: [16]std.posix.iovec = undefined,
    recv_msgs: [16]linux.mmsghdr = undefined,
    qpack_req_buf: [2048]u8 = undefined,
    qpack_req_len: usize = 0,
    // 预组装的完整请求流字节：HEADERS 帧 + DATA 帧（含 body），全部流共享
    req_stream: []u8 = &.{},
    req_stream_len: usize = 0,
    data: ?[]const u8 = null,
    // QPACK 动态表（响应方向解码用）和 encoder stream ID 追踪
    qpack_dyn_table: qpack_dyn.DynTable = .{},
    qpack_encoder_stream_id: i64 = -1,
    qpack_encoder_stream_first_byte: bool = false,

    metrics: ?*metrics.WorkerMetrics = null,
    // 服务端握手飞行数据缓冲（EE+Cert+CV+Finished），动态增长防大证书链溢出
    hs_flight: std.ArrayListUnmanaged(u8) = .empty,

    hs_start_ns: u64 = 0,
    hs_done: bool = false,
    pending_packets: ?*[16]PendingPacket = null,
    pending_count: usize = 0,
    pending_send_retry: bool = false,
    control_streams_opened: bool = false,
    control_stream_ids: [3]i64 = .{ -1, -1, -1 },
    control_stream_offsets: [3]usize = .{ 0, 0, 0 },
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

        const prov = try sharedCryptoProvider();

        const stream_slots = try allocator.alloc(StreamSlot, @max(1, max_streams));
        errdefer allocator.free(stream_slots);
        var ready_slots = try std.DynamicBitSetUnmanaged.initFull(allocator, stream_slots.len);
        errdefer ready_slots.deinit(allocator);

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
            .stream_slots = stream_slots,
            .ready_slots = ready_slots,
            .ready_count = stream_slots.len,
            .tls = try quic_tls.QuicClientTls.init(),
            .crypto_prov = prov,
            .allocator = allocator,
            .data = data,
        };

        for (conn.stream_slots, 0..) |*slot, index| slot.* = .{ .index = index };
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
        self.qpack_dyn_table.deinit(self.allocator);
        self.hs_flight.deinit(self.allocator);
        if (self.pending_packets) |p| self.allocator.destroy(p);
        if (self.req_stream.len > 0) self.allocator.free(self.req_stream);
        // crypto_prov 是进程内单例，不随连接销毁（见 sharedCryptoProvider）
        self.ready_slots.deinit(self.allocator);
        self.allocator.free(self.stream_slots);
    }

    pub fn startConnect(self: *Http3Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        self.metrics = m;
        // 重连退避门
        if (conn_fsm.gateReconnect(self, time.nanoTimestamp())) return;
        self.cleanup(epoll_fd);

        const sock = c.socket(self.target_addr.ss_family, c.SOCK_DGRAM | c.SOCK_NONBLOCK, 0);
        if (sock < 0) {
            m.recordConnectErrorAt(time.nanoTimestamp());
            self.scheduleReconnect(epoll_fd, .connection_closed);
            return;
        }
        self.fd = sock;

        const one: c_int = 1;
        _ = c.setsockopt(self.fd, c.SOL_SOCKET, c.SO_REUSEADDR, &one, @sizeOf(c_int));
        // 默认 4MB（原 16MB）：QUIC 的 socket 缓冲是内核侧上限，-c 100 时 16MB 会
        // 允许 GB 级突发占用；高 BDP 场景用 --sock-buf 显式放大
        const buf_size: c_int = if (self.sock_buf_bytes > 0) self.sock_buf_bytes else 4 * 1024 * 1024;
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
            self.scheduleReconnect(epoll_fd, .connection_closed);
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
            self.scheduleReconnect(epoll_fd, .connection_closed);
            return;
        }

        // 初始化 ngtcp2 客户端实例
        try initNgtcp2Client(self, m);

        self.hs_start_ns = time.nanoTimestamp();
        self.hs_done = false;
        self.last_activity_ns = self.hs_start_ns;
        self.state = .handshaking;

        // 触发发送 Client Initial 包
        try self.driveSend(epoll_fd, m);
    }

    pub fn ensurePendingPackets(self: *Http3Conn) !void {
        if (self.pending_packets == null) self.pending_packets = try self.allocator.create([16]PendingPacket);
    }

    /// Retain unsent datagrams, which ngtcp2 has already registered in flight.
    pub fn flushPendingPackets(self: *Http3Conn, m: *metrics.WorkerMetrics) void {
        self.flushPendingPacketsWith(m, struct {
            fn send(fd: c_int, msgs: *[16]linux.mmsghdr, count: u32) usize {
                return linux.sendmmsg(fd, msgs, count, 0);
            }
        }.send);
    }

    fn flushPendingPacketsWith(self: *Http3Conn, m: *metrics.WorkerMetrics, comptime send: fn (c_int, *[16]linux.mmsghdr, u32) usize) void {
        if (self.pending_count == 0) return;
        const packets = self.pending_packets.?;
        for (0..self.pending_count) |i| {
            self.send_iovs[i].base = &packets[i].bytes;
            self.send_iovs[i].len = packets[i].len;
            self.send_msgs[i].hdr.iov = @ptrCast(&self.send_iovs[i]);
            self.send_msgs[i].hdr.iovlen = 1;
            self.send_msgs[i].len = 0;
        }
        const result = send(self.fd, &self.send_msgs, @intCast(self.pending_count));
        const err = linux.errno(result);
        const now = time.nanoTimestamp();
        const counted = m.isMeasurementOpenAt(now);
        if (counted) {
            const batches = &m.generator.h3_udp_batches;
            batches.send_calls += 1;
            batches.send_attempted_datagrams += self.pending_count;
            batches.send_batch_sizes[self.pending_count - 1] += 1;
            batches.send_retry_calls += @intFromBool(self.pending_send_retry);
            switch (err) {
                .AGAIN => batches.send_eagain_calls += 1,
                .INTR => batches.send_eintr_calls += 1,
                .SUCCESS => batches.send_partial_calls += @intFromBool(result < self.pending_count),
                else => batches.send_error_calls += 1,
            }
        }
        if (err != .SUCCESS) {
            self.pending_send_retry = true;
            if (err != .AGAIN and err != .INTR) m.recordReadWriteErrorAt(now);
            return;
        }
        const sent: usize = @min(result, self.pending_count);
        if (counted) m.generator.h3_udp_datagrams_sent += sent;
        for (0..sent) |i| {
            if (packets[i].first_slot) |slot| {
                if (slot.active and slot.stream_id == packets[i].stream_id) {
                    slot.start_ns = now;
                    slot.measured = counted;
                    slot.first_packet_sent = true;
                    if (counted) m.recordRequestSent(now, slot.sched_ns);
                }
            }
            if (counted) m.bytes_sent += self.send_msgs[i].len;
        }
        std.mem.copyForwards(PendingPacket, packets[0 .. self.pending_count - sent], packets[sent..self.pending_count]);
        self.pending_count -= sent;
        self.pending_send_retry = self.pending_count != 0;
    }

    /// 发射 HTTP/3 请求流，填充在途并发槽位。
    ///
    /// ngtcp2 writev_stream 返回值按以下规则处理：
    ///   STREAM_DATA_BLOCKED -> 等待该流的流控信用，其他流可继续发送；
    ///   其他 nwrite < 0 -> 错误；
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
        self.ensurePendingPackets() catch {
            m.recordReadWriteErrorAt(time.nanoTimestamp());
            return;
        };
        self.flushPendingPackets(m);
        if (self.pending_count != 0) return;
        self.expiry_ns = null;
        openControlStreams(self, m);
        if (!self.control_streams_opened or self.pending_count != 0) return;

        const now = time.nanoTimestamp();
        const req_len = self.req_stream_len;
        const BATCH_SIZE = 16;
        const pkt_bufs = self.pending_packets.?;
        var batch_count: usize = 0;
        var allow_new_streams = true;

        var ready = self.ready_slots.iterator(.{});
        stream_loop: while (ready.next()) |index| {
            const slot = &self.stream_slots[index];
            if (!slot.active) {
                if (!allow_new_streams) continue;
                const at_cutoff = m.measurement_end_ns != 0 and time.nanoTimestamp() >= m.measurement_end_ns;
                if (at_cutoff) {
                    allow_new_streams = false;
                } else if (!m.tryAcquireRequest()) {
                    if (!self.awaiting_rate) {
                        self.awaiting_rate = true;
                        m.awaiting_rate_count += 1;
                    }
                    allow_new_streams = false;
                }
                if (!allow_new_streams) {
                    if (!self.hasIncompleteRequests()) break;
                    continue;
                }
                if (self.awaiting_rate) {
                    self.awaiting_rate = false;
                    m.awaiting_rate_count -= 1;
                }
                var stream_id: i64 = -1;
                const open_rv = c.ngtcp2_conn_open_bidi_stream(self.conn.?, &stream_id, slot);
                if (open_rv != 0) {
                    // 服务端流信用未授予 / 已达上限：这里必须退还令牌并留下证据，
                    // 否则表现为整轮 0 请求 0 错误，无法与链路故障区分。
                    handshake_diag.log(self.id, "bidi_open_failed", self.active_stream_count, @intCast(-open_rv));
                    m.refundRequestTokens(1);
                    break;
                }
                // 先置槽位以绑定 ngtcp2 回调；metric 提交延后到首包 sendmmsg 成功
                prepareStreamSlot(slot, stream_id, now, m.last_acquired_sched_ns, false, self.allocator);
                self.active_stream_count += 1;
            }

            // 循环 writev_stream 生成该流剩余请求字节的包
            while (slot.offered < req_len) {
                if (batch_count >= BATCH_SIZE) {
                    self.pending_count = batch_count;
                    self.flushPendingPackets(m);
                    batch_count = 0;
                    if (self.pending_count != 0) break :stream_loop;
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
                    &pkt_bufs[batch_count].bytes,
                    pkt_bufs[batch_count].bytes.len,
                    &pdatalen,
                    c.NGTCP2_WRITE_STREAM_FLAG_FIN,
                    slot.stream_id,
                    &vecs,
                    1,
                    now,
                );

                if (nwrite == c.NGTCP2_ERR_STREAM_DATA_BLOCKED) break;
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

                pkt_bufs[batch_count].len = @intCast(nwrite);
                pkt_bufs[batch_count].first_slot = if (is_first_data_packet) slot else null;
                pkt_bufs[batch_count].stream_id = slot.stream_id;
                batch_count += 1;

                if (!carries_data) break; // 控制包：该流数据暂不可发，等下一轮
                if (slot.offered >= req_len) {
                    self.ready_slots.unset(index);
                    self.ready_count -= 1;
                    break; // FIN 已随末包发出
                }
            }
        }

        if (batch_count > 0) {
            self.pending_count = batch_count;
            self.flushPendingPackets(m);
        }
        _ = c.ngtcp2_conn_update_pkt_tx_time(self.conn.?, now);
    }

    /// ngtcp2 为本地创建的双向流保存槽地址。槽可能在旧流关闭前被复用，
    /// 因此回调仍需比较流 ID，忽略指向已复用槽的旧回调。
    pub fn callbackSlot(stream_id: i64, stream_user_data: ?*anyopaque) ?*StreamSlot {
        if ((stream_id & 0x03) != 0) return null;
        const slot: *StreamSlot = @ptrCast(@alignCast(stream_user_data orelse return null));
        return if (slot.active and slot.stream_id == stream_id) slot else null;
    }

    pub fn getExpiry(self: *Http3Conn) ?u64 {
        const conn = self.conn orelse return null;
        if (self.expiry_ns) |expiry| return expiry;
        const expiry = c.ngtcp2_conn_get_expiry(conn);
        self.expiry_ns = expiry;
        return expiry;
    }

    pub fn needsFill(self: *const Http3Conn) bool {
        return self.ready_count != 0;
    }

    pub fn hasIncompleteRequests(self: *const Http3Conn) bool {
        // Each free slot is ready. The remaining ready slots hold a request with bytes still to offer.
        return self.ready_count > self.stream_slots.len - self.active_stream_count;
    }

    pub fn driveSend(self: *Http3Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics) anyerror!void {
        _ = epoll_fd;
        if (self.conn == null) return;
        try self.ensurePendingPackets();
        self.flushPendingPackets(m);
        if (self.pending_count != 0) return;

        // 处理 ngtcp2 定时器到期（PTO/loss detection 等）
        const expiry = self.getExpiry() orelse return;
        self.expiry_ns = null;
        var now = time.nanoTimestamp();
        if (expiry <= now) {
            _ = c.ngtcp2_conn_handle_expiry(self.conn.?, now);
            now = time.nanoTimestamp();
        }

        const BATCH_SIZE = 16;
        const pkt_bufs = self.pending_packets.?;

        for (0..64) |_| {
            var count: usize = 0;
            while (count < BATCH_SIZE) {
                const nwrite = c.ngtcp2_conn_write_pkt_versioned(
                    self.conn.?,
                    &self.path_info,
                    c.NGTCP2_PKT_INFO_VERSION,
                    null,
                    &pkt_bufs[count].bytes,
                    pkt_bufs[count].bytes.len,
                    now,
                );
                if (nwrite <= 0) break;

                pkt_bufs[count].len = @intCast(nwrite);
                pkt_bufs[count].first_slot = null;
                count += 1;
            }

            if (count == 0) break;

            self.pending_count = count;
            self.flushPendingPackets(m);
            if (self.pending_count != 0) break;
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
            // Use the same receive-burst timestamp as the existing byte accounting.
            if (!have_now) now = time.nanoTimestamp();
            const counted = m.isMeasurementOpenAt(now);
            if (counted) {
                const batches = &m.generator.h3_udp_batches;
                batches.recv_calls += 1;
                switch (err) {
                    .SUCCESS => {
                        batches.recv_datagrams += nrecvd;
                        if (nrecvd != 0) batches.recv_batch_sizes[nrecvd - 1] += 1;
                    },
                    .AGAIN => batches.recv_eagain_calls += 1,
                    else => batches.recv_error_calls += 1,
                }
            }
            if (err != .SUCCESS) {
                if (err == .AGAIN) break;
                m.recordReadWriteErrorAt(time.nanoTimestamp());
                break;
            } else if (nrecvd == 0) {
                break;
            }

            if (!have_now) {
                have_now = true;
                self.expiry_ns = null;
            }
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
                        if (rv == c.NGTCP2_ERR_DRAINING or rv == c.NGTCP2_ERR_CLOSING) {
                            // Retire requests at the observed connection close instead of
                            // leaving them in flight until the worker's hard stop.
                            self.cleanup(epoll_fd);
                            return;
                        }
                        std.debug.print("DEBUG H3 READ_PKT FAILED: rv={d} ({s}) len={d}\n", .{ rv, std.mem.span(c.ngtcp2_strerror(rv)), r });
                        // QUIC 协议/解密致命错误：拆除并重连，避免连接进入破损态继续发包
                        if (self.state == .handshaking) {
                            m.recordConnectErrorAt(time.nanoTimestamp());
                        } else {
                            m.recordReadWriteErrorAt(time.nanoTimestamp());
                        }
                        self.cleanupWithReason(epoll_fd, .quic_protocol);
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
            handshake_diag.log(self.id, "handshake_completed", time.nanoTimestamp() - self.hs_start_ns, self.hs_flight.items.len);
            // 握手完成记账与退避清零收敛到 conn_fsm（metrics 可能尚未挂上，故传可空指针）
            conn_fsm.noteHandshakeDone(self, self.metrics, time.nanoTimestamp());
        }

        // 尝试发送握手响应或数据包
        try self.driveSend(epoll_fd, m);

        // 如果连接已激活，继续补充流
        if (self.state == .active) {
            self.fillStreams(m);
            try self.driveSend(epoll_fd, m);
        }
    }

    fn scheduleReconnect(self: *Http3Conn, epoll_fd: c_int, reason: metrics.H3FailureReason) void {
        self.cleanupWithReason(epoll_fd, reason);
        conn_fsm.armBackoff(self, time.nanoTimestamp());
    }

    pub fn maintain(self: *Http3Conn, epoll_fd: c_int, m: *metrics.WorkerMetrics, now: u64, timeout_ns: u64) void {
        switch (self.state) {
            .backoff => {
                if (conn_fsm.backoffExpired(self, now)) {
                    self.startConnect(epoll_fd, m) catch { swallowed.note(.http_connect); };
                }
            },
            .handshaking, .active => {
                const expecting = self.state == .handshaking or
                    (self.state == .active and self.active_stream_count > 0);
                const effective_timeout = if (m.measurement_end_ns != 0 and now >= m.measurement_end_ns)
                    @min(timeout_ns, 2_000_000_000)
                else
                    timeout_ns;
                if (expecting and conn_fsm.isIdleTimeout(self, now, effective_timeout)) {
                    m.recordTimeoutErrorAt(time.nanoTimestamp());
                    self.scheduleReconnect(epoll_fd, .timeout);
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

    pub fn completeStream(self: *Http3Conn, slot: *StreamSlot, status: u16, m: *metrics.WorkerMetrics) void {
        self.completeStreamWithReason(slot, status, m, .response_protocol);
    }

    pub fn closeStream(self: *Http3Conn, slot: *StreamSlot, m: *metrics.WorkerMetrics) void {
        self.completeStreamWithReason(slot, 0, m, .stream_closed);
    }

    fn completeStreamWithReason(self: *Http3Conn, slot: *StreamSlot, status: u16, m: *metrics.WorkerMetrics, reason: metrics.H3FailureReason) void {
        const now = time.nanoTimestamp();
        if (completeStreamSlot(slot, status, now, m, self.allocator, reason)) {
            if (!self.ready_slots.isSet(slot.index)) {
                self.ready_slots.set(slot.index);
                self.ready_count += 1;
            }
            self.active_stream_count -= 1;
        }
    }

    pub fn cleanup(self: *Http3Conn, epoll_fd: c_int) void {
        self.cleanupWithReason(epoll_fd, .connection_closed);
    }

    fn cleanupWithReason(self: *Http3Conn, epoll_fd: c_int, reason: metrics.H3FailureReason) void {
        self.expiry_ns = null;
        if (self.metrics) |m| {
            if (self.awaiting_rate) m.awaiting_rate_count -= 1;
            const now = time.nanoTimestamp();
            for (self.stream_slots) |*slot| {
                if (slot.active and slot.measured) {
                    m.recordH3FailureAt(now -| slot.start_ns, now, reason, slot.recv_offset != 0);
                    slot.measured = false;
                }
            }
        }
        if (self.fd >= 0) {
            if (epoll_fd >= 0) _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_DEL, self.fd, null);
            _ = c.close(self.fd);
            self.fd = -1;
        }
        if (self.conn) |cn| {
            c.ngtcp2_conn_del(cn);
            self.conn = null;
        }
        self.state = .closed;
        self.awaiting_rate = false;
        self.active_stream_count = 0;
        self.pending_count = 0;
        self.pending_send_retry = false;
        self.control_streams_opened = false;
        self.control_stream_ids = .{ -1, -1, -1 };
        self.control_stream_offsets = .{ 0, 0, 0 };
        self.qpack_dyn_table.clear(self.allocator);
        self.hs_flight.clearRetainingCapacity();
        self.last_activity_ns = 0;
        self.ready_slots.setRangeValue(.{ .start = 0, .end = self.stream_slots.len }, true);
        self.ready_count = self.stream_slots.len;
        for (self.stream_slots) |*slot| retireStreamSlot(slot, self.allocator);
    }
};

test "http3: ready slot accounting distinguishes new requests from continuations" {
    const allocator = std.testing.allocator;
    var conn = try Http3Conn.initDefault(allocator, 0, "127.0.0.1", 443, null, "/", "localhost", 2);
    defer conn.deinit();
    var m = metrics.WorkerMetrics{ .awaiting_rate_count = 1 };
    conn.metrics = &m;
    conn.awaiting_rate = true;
    try std.testing.expect(!conn.hasIncompleteRequests());
    conn.stream_slots[1].active = true;
    conn.active_stream_count = 1;
    try std.testing.expect(conn.hasIncompleteRequests());
    conn.ready_slots.unset(1);
    conn.ready_count -= 1;
    try std.testing.expect(!conn.hasIncompleteRequests());
    conn.cleanup(-1);
    try std.testing.expect(!conn.awaiting_rate);
    try std.testing.expectEqual(@as(u64, 0), m.awaiting_rate_count);
    try std.testing.expect(!conn.hasIncompleteRequests());
}

test "http3: completed slots become ready and ignore callbacks from old streams" {
    const allocator = std.testing.allocator;
    var conn = try Http3Conn.initDefault(allocator, 0, "127.0.0.1", 443, null, "/", "localhost", 1);
    defer conn.deinit();

    const slot = &conn.stream_slots[0];
    prepareStreamSlot(slot, 0, 10, 0, false, allocator);
    slot.offered = conn.req_stream_len;
    conn.ready_slots.unset(0);
    conn.ready_count = 0;
    conn.active_stream_count = 1;

    var m = metrics.WorkerMetrics{};
    conn.completeStream(slot, 0, &m);
    try std.testing.expect(conn.ready_slots.isSet(0));
    try std.testing.expectEqual(@as(usize, 1), conn.ready_count);
    try std.testing.expectEqual(@as(usize, 0), conn.active_stream_count);

    prepareStreamSlot(slot, 4, 20, 0, false, allocator);
    try std.testing.expect(Http3Conn.callbackSlot(0, slot) == null);
    try std.testing.expect(Http3Conn.callbackSlot(4, slot) == slot);
    retireStreamSlot(slot, allocator);
}

test "http3: pending UDP packets survive EAGAIN and partial submission" {
    const a = std.testing.allocator;
    var conn = try Http3Conn.initDefault(a, 0, "127.0.0.1", 443, null, "/", "localhost", 2);
    defer conn.deinit();
    try conn.ensurePendingPackets();
    var m = metrics.WorkerMetrics{ .measurement_active = true };
    var first = StreamSlot{ .active = true, .stream_id = 0 };
    var second = StreamSlot{ .active = true, .stream_id = 4 };
    const q = conn.pending_packets.?;
    q[0] = .{ .len = 1, .first_slot = &first, .stream_id = 0 };
    q[1] = .{ .len = 1, .first_slot = &second, .stream_id = 4 };
    q[0].bytes[0] = 42;
    q[1].bytes[0] = 43;
    conn.pending_count = 2;
    conn.flushPendingPacketsWith(&m, struct {
        fn send(_: c_int, _: *[16]linux.mmsghdr, _: u32) usize {
            return @bitCast(@as(isize, -11));
        }
    }.send);
    try std.testing.expectEqual(@as(usize, 2), conn.pending_count);
    try std.testing.expectEqual(@as(u64, 0), m.requests_sent);
    try std.testing.expectEqual(@as(u64, 0), m.generator.h3_udp_datagrams_sent);
    conn.flushPendingPacketsWith(&m, struct {
        fn send(_: c_int, msgs: *[16]linux.mmsghdr, _: u32) usize {
            msgs[0].len = 1;
            return 1;
        }
    }.send);
    try std.testing.expectEqual(@as(usize, 1), conn.pending_count);
    try std.testing.expectEqual(@as(u8, 43), q[0].bytes[0]);
    try std.testing.expectEqual(@as(u64, 1), m.requests_sent);
    try std.testing.expectEqual(@as(u64, 1), m.generator.h3_udp_datagrams_sent);
    try std.testing.expect(first.measured);
    try std.testing.expect(!second.measured);
    conn.flushPendingPacketsWith(&m, struct {
        fn send(_: c_int, msgs: *[16]linux.mmsghdr, _: u32) usize {
            msgs[0].len = 1;
            return 1;
        }
    }.send);
    try std.testing.expectEqual(@as(usize, 0), conn.pending_count);
    try std.testing.expectEqual(@as(u64, 2), m.requests_sent);
    try std.testing.expectEqual(@as(u64, 2), m.generator.h3_udp_datagrams_sent);
    try std.testing.expect(second.measured);
    const batches = m.generator.h3_udp_batches;
    try std.testing.expectEqual(@as(u64, 3), batches.send_calls);
    try std.testing.expectEqual(@as(u64, 5), batches.send_attempted_datagrams);
    try std.testing.expectEqual(@as(u64, 1), batches.send_eagain_calls);
    try std.testing.expectEqual(@as(u64, 1), batches.send_partial_calls);
    try std.testing.expectEqual(@as(u64, 2), batches.send_retry_calls);
    try std.testing.expectEqual(@as(u64, 1), batches.send_batch_sizes[0]);
    try std.testing.expectEqual(@as(u64, 2), batches.send_batch_sizes[1]);
    try std.testing.expect(!conn.pending_send_retry);
}

test "http3: drain cleanup counts each measured request once by reason and response phase" {
    const a = std.testing.allocator;
    var conn = try Http3Conn.initDefault(a, 0, "127.0.0.1", 443, null, "/", "localhost", 3);
    defer conn.deinit();
    var m = metrics.WorkerMetrics{ .measurement_active = true, .measurement_end_ns = 1 };
    conn.metrics = &m;
    prepareStreamSlot(&conn.stream_slots[0], 0, 0, 0, true, a);
    prepareStreamSlot(&conn.stream_slots[1], 4, 0, 0, true, a);
    prepareStreamSlot(&conn.stream_slots[2], 8, 0, 0, false, a);
    conn.stream_slots[1].recv_offset = 1;
    conn.cleanupWithReason(-1, .timeout);
    conn.cleanup(-1);
    try std.testing.expectEqual(@as(u64, 2), m.requests_drained_failed);
    try std.testing.expectEqual(@as(u64, 2), m.generator.h3_drain_failures.timeout);
    try std.testing.expectEqual(@as(u64, 1), m.generator.h3_drain_failures.awaiting_response);
    try std.testing.expectEqual(@as(u64, 1), m.generator.h3_drain_failures.response_started);
    try std.testing.expectEqual(@as(u64, 0), m.generator.h3_drain_failures.connection_closed);
}
