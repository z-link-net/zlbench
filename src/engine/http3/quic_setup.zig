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
pub fn openControlStreams(self: *Http3Conn) void {
    if (self.control_streams_opened or self.conn == null) return;
    self.control_streams_opened = true;

    // HTTP/3 SETTINGS 帧 (RFC 9114 §7.2.4)
    // 帧 type=0x04, length=变长, payload=键值对
    // 键值对格式: identifier(QUIC varint) + value(QUIC varint)
    // QUIC varint (RFC 9000 §16): 2-bit length prefix + N-bit value
    //   < 64      → 1 byte (00xxxxxx)
    //   < 16384   → 2 bytes (01xxxxxx xxxxxxxx)
    //   < 2^30    → 4 bytes (10xxxxxx ...)
    //
    //   0x01 = SETTINGS_QPACK_MAX_TABLE_CAPACITY = 4096 → 0x50, 0x00
    //   0x07 = SETTINGS_QPACK_BLOCKED_STREAMS = 100     → 0x40, 0x64
    //   0x06 = SETTINGS_MAX_FIELD_SECTION_SIZE = 16384  → 0x80, 0x00, 0x40, 0x00
    const settings_payload = [_]u8{
        0x01, // identifier: QPACK_MAX_TABLE_CAPACITY (1-byte varint)
        0x50, 0x00, // value: 4096 (2-byte QUIC varint)
        0x07, // identifier: QPACK_BLOCKED_STREAMS (1-byte varint)
        0x40, 0x64, // value: 100 (2-byte QUIC varint)
        0x06, // identifier: MAX_FIELD_SECTION_SIZE (1-byte varint)
        0x80, 0x00, 0x40, 0x00, // value: 16384 (4-byte QUIC varint)
    };
    // SETTINGS 帧 payload 长度 = 12 字节 → 1-byte varint: 0x0c
    const control_stream_payload = [_]u8{ 0x00, 0x04, 0x0c } ++ settings_payload;

    const payloads = [_][]const u8{
        &control_stream_payload, // Control Stream + SETTINGS(含 QPACK 配置)
        &[_]u8{0x02}, // QPACK Encoder stream type
        &[_]u8{0x03}, // QPACK Decoder stream type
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
