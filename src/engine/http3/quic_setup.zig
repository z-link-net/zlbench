//! QUIC 连接装配与 HTTP/3 控制流建立。
//!
//! 从 engine/http3.zig 拆出：一块是 ngtcp2 客户端的回调表组装 + 连接对象创建 +
//! 传输参数宣告，一块是按 RFC 9114 §6.2 打开控制流与 QPACK 单向流。两者都只在
//! 建链期跑一次，不在每请求热路径上；拆出来后 http3.zig 只留状态机与事件泵。
//!
//! 切块判据：块内没有任何 self.方法() 调用（只读写连接字段），因此父文件无需为它
//! 放宽任何私有成员的可见性。

const std = @import("std");
const http3 = @import("../http3.zig");
const callbacks = @import("callbacks.zig");

// 父模块绑定：保持与 engine/http3.zig 同一份 C 命名空间与类型（见 engine/csys.zig）。
const Http3Conn = http3.Http3Conn;
const c = http3.c;
const metrics = http3.metrics;
const time = http3.time;
const quic_tls = http3.quic_tls;
const ngtcp2_crypto = http3.ngtcp2_crypto;
const linux = std.os.linux;

const ackedStreamDataOffsetCallback = callbacks.ackedStreamDataOffsetCallback;
const clientInitialCallback = callbacks.clientInitialCallback;
const getNewConnectionId2Callback = callbacks.getNewConnectionId2Callback;
const getNewConnectionIdCallback = callbacks.getNewConnectionIdCallback;
const getPathChallengeData2Callback = callbacks.getPathChallengeData2Callback;
const getPathChallengeDataCallback = callbacks.getPathChallengeDataCallback;
const randCallback = callbacks.randCallback;
const recvCryptoDataCallback = callbacks.recvCryptoDataCallback;
const recvRetryCallback = callbacks.recvRetryCallback;
const recvStreamDataCallback = callbacks.recvStreamDataCallback;
const removeConnectionIdCallback = callbacks.removeConnectionIdCallback;
const streamCloseCallback = callbacks.streamCloseCallback;
const updateKeyCallback = callbacks.updateKeyCallback;
const versionNegotiationCallback = callbacks.versionNegotiationCallback;
const handshake_diag = @import("handshake_diag.zig");
pub fn initNgtcp2Client(self: *Http3Conn, m: *metrics.WorkerMetrics) !void {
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
///
/// SETTINGS 帧宣告 QPACK 动态表能力：
///   - SETTINGS_QPACK_MAX_TABLE_CAPACITY (0x01) = 4096 字节
///   - SETTINGS_QPACK_BLOCKED_STREAMS (0x07) = 100
/// 这让服务端知道客户端可以解码动态表引用，从而在响应中复用动态表条目，
/// 减少 benchmark 高并发场景下的响应头字节开销。
// ngtcp2 retains stream data until acknowledgment. These bytes must outlive
// every connection and its retransmissions.
const control_payload = [_]u8{ 0x00, 0x04, 0x0b, 0x01, 0x50, 0x00, 0x07, 0x40, 0x64, 0x06, 0x80, 0x00, 0x40, 0x00 };
const encoder_payload = [_]u8{0x02};
const decoder_payload = [_]u8{0x03};
const control_payloads = [_][]const u8{ &control_payload, &encoder_payload, &decoder_payload };

pub fn openControlStreams(self: *Http3Conn, m: *metrics.WorkerMetrics) void {
    if (self.control_streams_opened or self.conn == null) return;
    const now = time.nanoTimestamp();
    for (control_payloads, 0..) |payload, i| {
        if (self.control_stream_ids[i] < 0) {
            var id: i64 = -1;
            const rv = c.ngtcp2_conn_open_uni_stream(self.conn.?, &id, null);
            if (rv != 0) {
                // 控制流打不开 ⇒ control_streams_opened 永不为真 ⇒ fillStreams 直接返回，
                // 整轮 0 请求且 0 错误（报表看起来像"链路不通"）。必须留下归因证据。
                handshake_diag.log(self.id, "control_open_uni_failed", @intCast(i), @intCast(-rv));
                return;
            }
            self.control_stream_ids[i] = id;
        }
        while (self.control_stream_offsets[i] < payload.len) {
            const packet = &self.pending_packets.?[0];
            const tail = payload[self.control_stream_offsets[i]..];
            var vec = c.ngtcp2_vec{ .base = @constCast(tail.ptr), .len = tail.len };
            var consumed: c.ngtcp2_ssize = -1;
            const nwrite = c.ngtcp2_conn_writev_stream_versioned(self.conn.?, &self.path_info, c.NGTCP2_PKT_INFO_VERSION, null, &packet.bytes, packet.bytes.len, &consumed, c.NGTCP2_WRITE_STREAM_FLAG_NONE, self.control_stream_ids[i], &vec, 1, now);
            if (nwrite <= 0) {
                logBlockState(self, "control_writev_stalled", i, @intCast(-nwrite));
                return;
            }
            if (consumed > 0) self.control_stream_offsets[i] += @intCast(consumed);
            packet.len = @intCast(nwrite);
            packet.first_slot = null;
            self.pending_count = 1;
            self.flushPendingPackets(m);
            _ = c.ngtcp2_conn_update_pkt_tx_time(self.conn.?, now);
            if (self.pending_count != 0) {
                logBlockState(self, "control_flush_pending", i, @intCast(self.pending_count));
                return;
            }
            if (consumed <= 0) {
                logBlockState(self, "control_no_progress", i, @intCast(consumed));
                return;
            }
        }
    }
    self.control_streams_opened = true;
}

/// 阻塞类诊断共用的连接态快照。只看 `nwrite == 0` 无法区分三类完全不同的病因：
///   - cwnd 被未确认报文占满（要等 ACK）；
///   - 定时器未到期（pacing / PTO 退避，要等时间）；
///   - 协议状态不允许发流数据（FC 信用 / 握手未完成）。
/// 因此把 conn_info + expiry + 控制流游标一次性打出来；env 未开启时零成本。
fn logBlockState(self: *Http3Conn, event: []const u8, idx: usize, detail: i64) void {
    if (!handshake_diag.enabled()) return;
    var info: c.ngtcp2_conn_info = std.mem.zeroes(c.ngtcp2_conn_info);
    c.ngtcp2_conn_get_conn_info_versioned(self.conn.?, c.NGTCP2_CONN_INFO_VERSION, &info);
    const now: u64 = @intCast(time.nanoTimestamp());
    const expiry = c.ngtcp2_conn_get_expiry(self.conn.?);
    handshake_diag.logkv(self.id, event, "idx={d} detail={d} cwnd={d} inflight={d} cwnd_left={d} until_expiry_ns={d} latest_rtt_ns={d} min_rtt_ns={d} pkt_sent={d} pkt_recv={d} uni_id={d} uni_off={d} pending={d}", .{
        idx,
        detail,
        info.cwnd,
        info.bytes_in_flight,
        c.ngtcp2_conn_get_cwnd_left(self.conn.?),
        expiry - now,
        info.latest_rtt,
        info.min_rtt,
        info.pkt_sent,
        info.pkt_recv,
        self.control_stream_ids[idx],
        self.control_stream_offsets[idx],
        self.pending_count,
    });
}
