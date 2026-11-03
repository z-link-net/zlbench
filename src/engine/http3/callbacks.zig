//! ngtcp2 客户端回调：密钥安装、流数据收讫、连接 ID 维护、Retry 与版本协商。
//!
//! 从 engine/http3.zig 拆出（383 行 callconv(.c) 回调）。这些函数通过 user_data 取回
//! *Http3Conn，与状态机主体是不同关注点；此处 import 父模块形成 import 环，
//! Zig 0.16 允许（函数体按需惰性分析），已由最小实验确认。
const std = @import("std");
const http3 = @import("../http3.zig");
pub const Http3Conn = http3.Http3Conn;
pub const c = http3.c;
pub const cp = http3.cp;
pub const ngtcp2_crypto = http3.ngtcp2_crypto;
pub const quic_tls = http3.quic_tls;

pub fn clientInitialCallback(conn: ?*c.ngtcp2_conn, user_data: ?*anyopaque) callconv(.c) c_int {
    if (conn == null or user_data == null) return c.NGTCP2_ERR_CALLBACK_FAILURE;
    const self: *Http3Conn = @ptrCast(@alignCast(user_data.?));

    // 1. 派生 Initial 密钥并安装
    const dcid_slice = self.dcid.data[0..self.dcid.datalen];
    const initial_sec = cp.deriveInitialSecrets(self.crypto_prov.provider(), dcid_slice) catch return c.NGTCP2_ERR_CALLBACK_FAILURE;

    // Client: tx = client_key, rx = server_key
    const tx_aead = ngtcp2_crypto.createAeadCtx(self.crypto_prov.provider(), &initial_sec.client_key, true) orelse return c.NGTCP2_ERR_CALLBACK_FAILURE;
    const tx_hp = ngtcp2_crypto.createHpCtx(self.crypto_prov.provider(), &initial_sec.client_hp) orelse return c.NGTCP2_ERR_CALLBACK_FAILURE;
    const rx_aead = ngtcp2_crypto.createAeadCtx(self.crypto_prov.provider(), &initial_sec.server_key, false) orelse return c.NGTCP2_ERR_CALLBACK_FAILURE;
    const rx_hp = ngtcp2_crypto.createHpCtx(self.crypto_prov.provider(), &initial_sec.server_hp) orelse return c.NGTCP2_ERR_CALLBACK_FAILURE;

    // 设置默认 crypto ctx
    var initial_crypto_ctx = std.mem.zeroes(c.ngtcp2_crypto_ctx);
    initial_crypto_ctx.aead.max_overhead = 16;
    initial_crypto_ctx.max_encryption = (1 << 23);
    initial_crypto_ctx.max_decryption_failure = (1 << 52);
    c.ngtcp2_conn_set_initial_crypto_ctx(conn.?, &initial_crypto_ctx);
    c.ngtcp2_conn_set_crypto_ctx(conn.?, &initial_crypto_ctx);

    const irv = c.ngtcp2_conn_install_initial_key(
        conn.?,
        &rx_aead,
        &initial_sec.server_iv,
        &rx_hp,
        &tx_aead,
        &initial_sec.client_iv,
        &tx_hp,
        cp.IV_LEN,
    );
    if (irv != 0) return c.NGTCP2_ERR_CALLBACK_FAILURE;

    // 2. 编码本地传输参数并生成 TLS 1.3 ClientHello
    var tp_buf: [256]u8 = undefined;
    const tp_len = c.ngtcp2_conn_encode_local_transport_params(conn.?, tp_buf[0..].ptr, tp_buf.len);
    if (tp_len < 0) return c.NGTCP2_ERR_CALLBACK_FAILURE;

    self.tls = quic_tls.QuicClientTls.init() catch return c.NGTCP2_ERR_CALLBACK_FAILURE;
    var ch_buf: [4096]u8 = undefined;
    const ch_len = self.tls.buildClientHello(&ch_buf, self.host, tp_buf[0..@intCast(tp_len)]) catch return c.NGTCP2_ERR_CALLBACK_FAILURE;

    // 3. 提交 ClientHello 到 INITIAL 级别
    const sub_rv = c.ngtcp2_conn_submit_crypto_data(conn.?, c.NGTCP2_ENCRYPTION_LEVEL_INITIAL, ch_buf[0..ch_len].ptr, ch_len);
    if (sub_rv != 0) return c.NGTCP2_ERR_CALLBACK_FAILURE;

    return 0;
}

pub fn recvCryptoDataCallback(
    conn: ?*c.ngtcp2_conn,
    encryption_level: c.ngtcp2_encryption_level,
    offset: u64,
    data: [*c]const u8,
    datalen: usize,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    _ = offset;
    if (conn == null or data == null or datalen == 0 or user_data == null) return 0;
    const self: *Http3Conn = @ptrCast(@alignCast(user_data.?));

    if (encryption_level == c.NGTCP2_ENCRYPTION_LEVEL_INITIAL) {
        // 1. 解析 ServerHello 并派生 Handshake 密钥
        self.tls.processServerHello(data[0..datalen]) catch |err| {
            std.debug.print("DEBUG H3 processServerHello failed: {any}\n", .{err});
            return c.NGTCP2_ERR_CRYPTO;
        };

        const rx_aead = ngtcp2_crypto.createAeadCtx(self.crypto_prov.provider(), &self.tls.hs_rx.key, false) orelse {
            std.debug.print("DEBUG H3 hs_rx createAeadCtx failed\n", .{});
            return c.NGTCP2_ERR_CRYPTO;
        };
        const rx_hp = ngtcp2_crypto.createHpCtx(self.crypto_prov.provider(), &self.tls.hs_rx.hp) orelse {
            std.debug.print("DEBUG H3 hs_rx createHpCtx failed\n", .{});
            return c.NGTCP2_ERR_CRYPTO;
        };
        const tx_aead = ngtcp2_crypto.createAeadCtx(self.crypto_prov.provider(), &self.tls.hs_tx.key, true) orelse {
            std.debug.print("DEBUG H3 hs_tx createAeadCtx failed\n", .{});
            return c.NGTCP2_ERR_CRYPTO;
        };
        const tx_hp = ngtcp2_crypto.createHpCtx(self.crypto_prov.provider(), &self.tls.hs_tx.hp) orelse {
            std.debug.print("DEBUG H3 hs_tx createHpCtx failed\n", .{});
            return c.NGTCP2_ERR_CRYPTO;
        };

        if (c.ngtcp2_conn_install_rx_handshake_key(conn.?, &rx_aead, &self.tls.hs_rx.iv, self.tls.hs_rx.iv.len, &rx_hp) != 0) {
            std.debug.print("DEBUG H3 install_rx_handshake_key failed\n", .{});
            return c.NGTCP2_ERR_CRYPTO;
        }
        if (c.ngtcp2_conn_install_tx_handshake_key(conn.?, &tx_aead, &self.tls.hs_tx.iv, self.tls.hs_tx.iv.len, &tx_hp) != 0) {
            std.debug.print("DEBUG H3 install_tx_handshake_key failed\n", .{});
            return c.NGTCP2_ERR_CRYPTO;
        }

        return 0;
    }

    if (encryption_level == c.NGTCP2_ENCRYPTION_LEVEL_HANDSHAKE) {
        // 2. 缓冲 Handshake Flight 并解析（动态增长，防大证书链溢出）
        const HS_FLIGHT_MAX = 512 * 1024;
        if (self.hs_flight.items.len + datalen > HS_FLIGHT_MAX) return c.NGTCP2_ERR_NOMEM;
        self.hs_flight.appendSlice(self.allocator, data[0..datalen]) catch return c.NGTCP2_ERR_NOMEM;

        const client_fin = self.tls.processHandshakeFlight(self.hs_flight.items) catch |err| {
            if (err == error.ServerFinishedNotFound) {
                // 等待后续分片到达
                return 0;
            }
            std.debug.print("DEBUG H3 processHandshakeFlight failed: {any}\n", .{err});
            return c.NGTCP2_ERR_CRYPTO;
        };

        // 解码对端 QUIC 传输参数
        if (self.tls.server_transport_params) |stp| {
            var decoded: c.ngtcp2_transport_params = undefined;
            const tp_rv = c.ngtcp2_transport_params_decode_versioned(c.NGTCP2_TRANSPORT_PARAMS_VERSION, &decoded, stp.ptr, stp.len);
            std.debug.print("DEBUG H3 tp_rv={d} orig_dcid_present={d} orig_dcid={x} init_scid_present={d} init_scid={x} max_payload={d} act_limit={d}\n", .{
                tp_rv,
                decoded.original_dcid_present,
                decoded.original_dcid.data[0..decoded.original_dcid.datalen],
                decoded.initial_scid_present,
                decoded.initial_scid.data[0..decoded.initial_scid.datalen],
                decoded.max_udp_payload_size,
                decoded.active_connection_id_limit,
            });
            const client_init_dcid = c.ngtcp2_conn_get_client_initial_dcid(conn.?);
            const client_cur_dcid = c.ngtcp2_conn_get_dcid(conn.?);
            if (client_init_dcid) |cid| {
                std.debug.print("DEBUG H3 client_init_dcid={x}\n", .{cid.*.data[0..cid.*.datalen]});
            }
            if (client_cur_dcid) |cid| {
                std.debug.print("DEBUG H3 client_cur_dcid={x}\n", .{cid.*.data[0..cid.*.datalen]});
            }

            const dec_rv = c.ngtcp2_conn_decode_and_set_remote_transport_params(conn.?, stp.ptr, stp.len);
            if (dec_rv != 0) {
                std.debug.print("DEBUG H3 decode_and_set_remote_transport_params failed: dec_rv={d} ({s})\n", .{ dec_rv, std.mem.span(c.ngtcp2_strerror(dec_rv)) });
                return c.NGTCP2_ERR_CRYPTO;
            }
        } else {
            std.debug.print("DEBUG H3 server_transport_params is null\n", .{});
            return c.NGTCP2_ERR_CRYPTO;
        }

        // 安装 1-RTT 应用数据密钥
        const rx_aead = ngtcp2_crypto.createAeadCtx(self.crypto_prov.provider(), &self.tls.app_rx.key, false) orelse return c.NGTCP2_ERR_CRYPTO;
        const rx_hp = ngtcp2_crypto.createHpCtx(self.crypto_prov.provider(), &self.tls.app_rx.hp) orelse return c.NGTCP2_ERR_CRYPTO;
        const tx_aead = ngtcp2_crypto.createAeadCtx(self.crypto_prov.provider(), &self.tls.app_tx.key, true) orelse return c.NGTCP2_ERR_CRYPTO;
        const tx_hp = ngtcp2_crypto.createHpCtx(self.crypto_prov.provider(), &self.tls.app_tx.hp) orelse return c.NGTCP2_ERR_CRYPTO;

        if (c.ngtcp2_conn_install_rx_key(conn.?, &self.tls.s_ap_traffic, self.tls.s_ap_traffic.len, &rx_aead, &self.tls.app_rx.iv, self.tls.app_rx.iv.len, &rx_hp) != 0) return c.NGTCP2_ERR_CRYPTO;
        if (c.ngtcp2_conn_install_tx_key(conn.?, &self.tls.c_ap_traffic, self.tls.c_ap_traffic.len, &tx_aead, &self.tls.app_tx.iv, self.tls.app_tx.iv.len, &tx_hp) != 0) return c.NGTCP2_ERR_CRYPTO;

        // 提交 Client Finished 握手消息
        if (c.ngtcp2_conn_submit_crypto_data(conn.?, c.NGTCP2_ENCRYPTION_LEVEL_HANDSHAKE, client_fin.ptr, client_fin.len) != 0) return c.NGTCP2_ERR_CRYPTO;

        // 通知 ngtcp2 TLS 握手消息已提交
        c.ngtcp2_conn_tls_handshake_completed(conn.?);

        return 0;
    }

    return 0;
}

pub fn recvStreamDataCallback(
    conn: ?*c.ngtcp2_conn,
    flags: u32,
    stream_id: i64,
    offset: u64,
    data: [*c]const u8,
    datalen: usize,
    user_data: ?*anyopaque,
    stream_user_data: ?*anyopaque,
) callconv(.c) c_int {
    _ = stream_user_data;
    if (user_data == null) return 0;
    const self: *Http3Conn = @ptrCast(@alignCast(user_data.?));

    if (conn) |c_conn| {
        if (datalen > 0) {
            c.ngtcp2_conn_extend_max_offset(c_conn, datalen);
            _ = c.ngtcp2_conn_extend_max_stream_offset(c_conn, stream_id, datalen);
        }
    }

    // 单向流（奇数 stream_id）：可能是 QPACK encoder/decoder stream 或控制流
    // QPACK encoder stream（type=0x02）携带服务端发来的动态表插入指令
    if ((stream_id & 0x02) != 0 and datalen > 0 and data != null) {
        const slice = data[0..datalen];
        var pos: usize = 0;
        // 首字节是 stream type，后续是 QPACK 指令
        if (offset == 0 and slice.len > 0) {
            // 记录 QPACK encoder stream ID 并跳过 type 字节
            if (slice[0] == 0x02) {
                self.qpack_encoder_stream_id = stream_id;
                self.qpack_encoder_stream_first_byte = true;
            }
            pos = 1;
        }
        if (self.qpack_encoder_stream_id == stream_id and pos < slice.len) {
            // 喂给 DynTable 处理动态表插入指令
            _ = self.qpack_dyn_table.feedEncoderStream(slice[pos..], self.allocator) catch {};
        }
        // 单向流不走请求/响应路径，直接返回
        return 0;
    }

    // 检查 FIN 标志位
    if ((flags & c.NGTCP2_STREAM_DATA_FLAG_FIN) != 0) {
        const slice = if (data != null and datalen > 0) data[0..datalen] else &.{};
        if (self.metrics) |m| {
            const slot = self.findSlot(stream_id) orelse return 0;
            if (offset != slot.recv_offset) {
                self.completeStream(stream_id, 0, m);
                return 0;
            }
            slot.recv_offset += datalen;
            const status = slot.response.feedWithDyn(slice, true, self.allocator, &self.qpack_dyn_table) catch {
                self.completeStream(stream_id, 0, m);
                return 0;
            };
            self.completeStream(stream_id, status orelse 0, m);
        }
    } else if (datalen > 0 and data != null) {
        const slot = self.findSlot(stream_id) orelse return 0;
        if (offset != slot.recv_offset) {
            if (self.metrics) |m| self.completeStream(stream_id, 0, m);
            return 0;
        }
        slot.recv_offset += datalen;
        _ = slot.response.feedWithDyn(data[0..datalen], false, self.allocator, &self.qpack_dyn_table) catch {
            if (self.metrics) |m| self.completeStream(stream_id, 0, m);
            return 0;
        };
    }

    return 0;
}

pub fn ackedStreamDataOffsetCallback(
    conn: ?*c.ngtcp2_conn,
    stream_id: i64,
    offset: u64,
    datalen: u64,
    user_data: ?*anyopaque,
    stream_user_data: ?*anyopaque,
) callconv(.c) c_int {
    _ = conn;
    _ = stream_id;
    _ = offset;
    _ = datalen;
    _ = user_data;
    _ = stream_user_data;
    return 0;
}

pub fn streamCloseCallback(
    conn: ?*c.ngtcp2_conn,
    flags: u32,
    stream_id: i64,
    app_error_code: u64,
    user_data: ?*anyopaque,
    stream_user_data: ?*anyopaque,
) callconv(.c) c_int {
    _ = flags;
    _ = app_error_code;
    _ = stream_user_data;
    if (conn) |c_conn| {
        if ((stream_id & 0x03) == 0) {
            c.ngtcp2_conn_extend_max_streams_bidi(c_conn, 1);
        }
    }
    if (user_data) |ud| {
        const self: *Http3Conn = @ptrCast(@alignCast(ud));
        if ((stream_id & 0x03) == 0) {
            if (self.metrics) |m| {
                self.completeStream(stream_id, 0, m);
            }
        }
    }
    return 0;
}

pub fn randCallback(dest: [*c]u8, destlen: usize, rand_ctx: [*c]const c.ngtcp2_rand_ctx) callconv(.c) void {
    _ = rand_ctx;
    quic_tls.fillRandom(dest[0..destlen]);
}

pub fn getNewConnectionIdCallback(
    conn: ?*c.ngtcp2_conn,
    cid: ?*c.ngtcp2_cid,
    token: [*c]u8,
    cidlen: usize,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    _ = conn;
    _ = user_data;
    if (cid) |c_cid| {
        c_cid.datalen = @intCast(cidlen);
        quic_tls.fillRandom(c_cid.data[0..cidlen]);
    }
    quic_tls.fillRandom(token[0..16]);
    return 0;
}

pub fn getNewConnectionId2Callback(
    conn: ?*c.ngtcp2_conn,
    cid: ?*c.ngtcp2_cid,
    token: ?*c.ngtcp2_stateless_reset_token,
    cidlen: usize,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    _ = conn;
    _ = user_data;
    if (cid) |c_cid| {
        c_cid.datalen = @intCast(cidlen);
        quic_tls.fillRandom(c_cid.data[0..cidlen]);
    }
    if (token) |t| {
        quic_tls.fillRandom(t.data[0..16]);
    }
    return 0;
}

pub fn removeConnectionIdCallback(conn: ?*c.ngtcp2_conn, cid: [*c]const c.ngtcp2_cid, user_data: ?*anyopaque) callconv(.c) c_int {
    _ = conn;
    _ = cid;
    _ = user_data;
    return 0;
}

pub fn updateKeyCallback(
    conn: ?*c.ngtcp2_conn,
    rx_secret: [*c]u8,
    tx_secret: [*c]u8,
    rx_aead_ctx: [*c]c.ngtcp2_crypto_aead_ctx,
    rx_iv: [*c]u8,
    tx_aead_ctx: [*c]c.ngtcp2_crypto_aead_ctx,
    tx_iv: [*c]u8,
    current_rx_secret: [*c]const u8,
    current_tx_secret: [*c]const u8,
    secretlen: usize,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    _ = conn;
    if (user_data == null) return c.NGTCP2_ERR_CALLBACK_FAILURE;
    const self: *Http3Conn = @ptrCast(@alignCast(user_data.?));
    const provider = self.crypto_prov.provider();

    if (rx_secret == null or tx_secret == null or
        current_rx_secret == null or current_tx_secret == null or secretlen != 32)
    {
        return c.NGTCP2_ERR_CALLBACK_FAILURE;
    }

    const cur_rx_sec = current_rx_secret[0..secretlen];
    const cur_tx_sec = current_tx_secret[0..secretlen];
    const new_rx_sec = rx_secret[0..secretlen];
    const new_tx_sec = tx_secret[0..secretlen];

    // RFC 9001 §6.1: Next Secret = HKDF-Expand-Label(secret, "quic ku", "", secretlen)
    cp.hkdfExpandLabel(provider, new_rx_sec, cur_rx_sec, "quic ku", "") catch return c.NGTCP2_ERR_CALLBACK_FAILURE;
    cp.hkdfExpandLabel(provider, new_tx_sec, cur_tx_sec, "quic ku", "") catch return c.NGTCP2_ERR_CALLBACK_FAILURE;

    // 派生新的 Key 与 IV
    var new_rx_key: [16]u8 = undefined;
    var new_tx_key: [16]u8 = undefined;
    cp.hkdfExpandLabel(provider, &new_rx_key, new_rx_sec, "quic key", "") catch return c.NGTCP2_ERR_CALLBACK_FAILURE;
    cp.hkdfExpandLabel(provider, &new_tx_key, new_tx_sec, "quic key", "") catch return c.NGTCP2_ERR_CALLBACK_FAILURE;

    if (rx_iv != null) {
        cp.hkdfExpandLabel(provider, rx_iv[0..cp.IV_LEN], new_rx_sec, "quic iv", "") catch return c.NGTCP2_ERR_CALLBACK_FAILURE;
    }
    if (tx_iv != null) {
        cp.hkdfExpandLabel(provider, tx_iv[0..cp.IV_LEN], new_tx_sec, "quic iv", "") catch return c.NGTCP2_ERR_CALLBACK_FAILURE;
    }

    if (rx_aead_ctx != null) {
        const wrap = ngtcp2_crypto.createAeadCtx(provider, &new_rx_key, false) orelse return c.NGTCP2_ERR_CALLBACK_FAILURE;
        rx_aead_ctx.* = wrap;
    }
    if (tx_aead_ctx != null) {
        const wrap = ngtcp2_crypto.createAeadCtx(provider, &new_tx_key, true) orelse return c.NGTCP2_ERR_CALLBACK_FAILURE;
        tx_aead_ctx.* = wrap;
    }

    return 0;
}

pub fn getPathChallengeDataCallback(conn: ?*c.ngtcp2_conn, data: [*c]u8, user_data: ?*anyopaque) callconv(.c) c_int {
    _ = conn;
    _ = user_data;
    quic_tls.fillRandom(data[0..c.NGTCP2_PATH_CHALLENGE_DATALEN]);
    return 0;
}

pub fn getPathChallengeData2Callback(conn: ?*c.ngtcp2_conn, data: ?*c.ngtcp2_path_challenge_data, user_data: ?*anyopaque) callconv(.c) c_int {
    _ = conn;
    _ = user_data;
    if (data) |d| {
        quic_tls.fillRandom(d.data[0..c.NGTCP2_PATH_CHALLENGE_DATALEN]);
    }
    return 0;
}

pub fn recvRetryCallback(conn: ?*c.ngtcp2_conn, hd: [*c]const c.ngtcp2_pkt_hd, user_data: ?*anyopaque) callconv(.c) c_int {
    // RFC 9000 §17.2.5：收到 Retry 后必须以 Retry SCID 作为新 DCID 重派生 Initial 密钥
    // 并重新安装（ngtcp2.h 明确要求），否则 Initial 包无法解密、握手必然失败。
    if (conn == null or hd == null or user_data == null) return c.NGTCP2_ERR_CALLBACK_FAILURE;
    const self: *Http3Conn = @ptrCast(@alignCast(user_data.?));
    const retry_hd = hd.*;

    self.dcid = retry_hd.scid;
    const dcid_slice = self.dcid.data[0..self.dcid.datalen];
    const initial_sec = cp.deriveInitialSecrets(self.crypto_prov.provider(), dcid_slice) catch return c.NGTCP2_ERR_CALLBACK_FAILURE;

    const tx_aead = ngtcp2_crypto.createAeadCtx(self.crypto_prov.provider(), &initial_sec.client_key, true) orelse return c.NGTCP2_ERR_CALLBACK_FAILURE;
    const tx_hp = ngtcp2_crypto.createHpCtx(self.crypto_prov.provider(), &initial_sec.client_hp) orelse return c.NGTCP2_ERR_CALLBACK_FAILURE;
    const rx_aead = ngtcp2_crypto.createAeadCtx(self.crypto_prov.provider(), &initial_sec.server_key, false) orelse return c.NGTCP2_ERR_CALLBACK_FAILURE;
    const rx_hp = ngtcp2_crypto.createHpCtx(self.crypto_prov.provider(), &initial_sec.server_hp) orelse return c.NGTCP2_ERR_CALLBACK_FAILURE;

    var initial_crypto_ctx = std.mem.zeroes(c.ngtcp2_crypto_ctx);
    initial_crypto_ctx.aead.max_overhead = 16;
    initial_crypto_ctx.max_encryption = (1 << 23);
    initial_crypto_ctx.max_decryption_failure = (1 << 52);
    c.ngtcp2_conn_set_initial_crypto_ctx(conn.?, &initial_crypto_ctx);
    c.ngtcp2_conn_set_crypto_ctx(conn.?, &initial_crypto_ctx);

    const irv = c.ngtcp2_conn_install_initial_key(
        conn.?,
        &rx_aead,
        &initial_sec.server_iv,
        &rx_hp,
        &tx_aead,
        &initial_sec.client_iv,
        &tx_hp,
        cp.IV_LEN,
    );
    if (irv != 0) return c.NGTCP2_ERR_CALLBACK_FAILURE;

    return 0;
}

pub fn versionNegotiationCallback(conn: ?*c.ngtcp2_conn, version: u32, client_dcid: [*c]const c.ngtcp2_cid, user_data: ?*anyopaque) callconv(.c) c_int {
    _ = conn;
    _ = version;
    _ = client_dcid;
    _ = user_data;
    return 0;
}
