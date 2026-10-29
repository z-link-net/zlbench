const std = @import("std");
const crypto = std.crypto;
const tls = crypto.tls;
const Sha256 = crypto.hash.sha2.Sha256;
const HkdfSha256 = crypto.kdf.hkdf.HkdfSha256;
const HmacSha256 = crypto.auth.hmac.sha2.HmacSha256;
const X25519 = crypto.dh.X25519;

pub const c = @cImport({
    @cInclude("openssl/rand.h");
});

pub fn fillRandom(buf: []u8) void {
    _ = c.RAND_bytes(buf.ptr, @intCast(buf.len));
}

pub const QuicKeySet = struct {
    key: [16]u8 = undefined,
    iv: [12]u8 = undefined,
    hp: [16]u8 = undefined,
};

pub const QuicClientTls = struct {
    priv_key: [32]u8 = undefined,
    pub_key: [32]u8 = undefined,
    transcript: Sha256,
    empty_hash: [32]u8 = undefined,
    zero_32: [32]u8 = [_]u8{0} ** 32,

    handshake_secret: [32]u8 = undefined,
    c_hs_traffic: [32]u8 = undefined,
    s_hs_traffic: [32]u8 = undefined,
    c_finished_key: [32]u8 = undefined,
    master_secret: [32]u8 = undefined,
    c_ap_traffic: [32]u8 = undefined,
    s_ap_traffic: [32]u8 = undefined,

    hs_tx: QuicKeySet = .{},
    hs_rx: QuicKeySet = .{},
    app_tx: QuicKeySet = .{},
    app_rx: QuicKeySet = .{},

    client_finished_buf: [36]u8 = undefined,
    server_transport_params: ?[]const u8 = null,

    pub fn init() !QuicClientTls {
        var self = QuicClientTls{
            .transcript = Sha256.init(.{}),
        };
        var seed: [32]u8 = undefined;
        fillRandom(&seed);
        const pair = X25519.KeyPair.generateDeterministic(seed) catch return error.TlsKeyGenFailed;
        self.priv_key = pair.secret_key;
        self.pub_key = pair.public_key;

        // 计算 empty hash
        Sha256.hash(&.{}, &self.empty_hash, .{});
        return self;
    }

    /// 构造包含 QUIC Transport Parameters 的 TLS 1.3 ClientHello 消息
    pub fn buildClientHello(
        self: *QuicClientTls,
        buf: []u8,
        host: []const u8,
        local_tp: []const u8,
    ) !usize {
        if (host.len > 0xFFFF or local_tp.len > 0xFFFF) return error.BufferTooSmall;
        if (buf.len < 1024) return error.BufferTooSmall;
        var p: usize = 0;

        // Handshake Header: Type=0x01 (ClientHello), Length=3 bytes (先留空待回填)
        buf[0] = 0x01;
        p = 4;

        // Legacy Version: 0x0303 (TLS 1.2)
        buf[p] = 0x03;
        buf[p + 1] = 0x03;
        p += 2;

        // Client Random (32B)
        fillRandom(buf[p .. p + 32]);
        p += 32;

        // Legacy Session ID（TLS 1.3 要求为空，否则服务端拒绝）
        buf[p] = 0;
        p += 1;

        // Cipher Suites: 1 suite (TLS_AES_128_GCM_SHA256 = 0x1301)
        std.mem.writeInt(u16, buf[p..][0..2], 2, .big);
        p += 2;
        std.mem.writeInt(u16, buf[p..][0..2], 0x1301, .big);
        p += 2;

        // Legacy Compression: 1 byte (0x00)
        buf[p] = 1;
        p += 1;
        buf[p] = 0;
        p += 1;

        // Extensions 长度留空待回填
        const ext_len_offset = p;
        p += 2;
        const ext_start = p;

        // 1. supported_versions (0x002b) -> TLS 1.3 (0x0304)
        if (p + 7 > buf.len) return error.BufferTooSmall;
        std.mem.writeInt(u16, buf[p..][0..2], 0x002b, .big);
        p += 2;
        std.mem.writeInt(u16, buf[p..][0..2], 3, .big); // ext len
        p += 2;
        buf[p] = 2; // version list len
        p += 1;
        std.mem.writeInt(u16, buf[p..][0..2], 0x0304, .big);
        p += 2;

        // 2. supported_groups (0x000a) -> X25519 (0x001d)
        if (p + 8 > buf.len) return error.BufferTooSmall;
        std.mem.writeInt(u16, buf[p..][0..2], 0x000a, .big);
        p += 2;
        std.mem.writeInt(u16, buf[p..][0..2], 4, .big); // ext len
        p += 2;
        std.mem.writeInt(u16, buf[p..][0..2], 2, .big); // group list len
        p += 2;
        std.mem.writeInt(u16, buf[p..][0..2], 0x001d, .big); // X25519
        p += 2;

        // 3. key_share (0x0033) -> X25519 Client Pub Key
        if (p + 44 > buf.len) return error.BufferTooSmall;
        std.mem.writeInt(u16, buf[p..][0..2], 0x0033, .big);
        p += 2;
        std.mem.writeInt(u16, buf[p..][0..2], 38, .big); // ext len (2+2+2+32)
        p += 2;
        std.mem.writeInt(u16, buf[p..][0..2], 36, .big); // client_shares len (2+2+32)
        p += 2;
        std.mem.writeInt(u16, buf[p..][0..2], 0x001d, .big); // group X25519
        p += 2;
        std.mem.writeInt(u16, buf[p..][0..2], 32, .big); // key_exchange len
        p += 2;
        @memcpy(buf[p .. p + 32], &self.pub_key);
        p += 32;

        // 4. server_name (SNI = 0x0000)
        if (host.len > 0) {
            if (p + 9 + host.len > buf.len) return error.BufferTooSmall;
            std.mem.writeInt(u16, buf[p..][0..2], 0x0000, .big);
            p += 2;
            const sni_list_len = host.len + 3;
            std.mem.writeInt(u16, buf[p..][0..2], @intCast(sni_list_len + 2), .big);
            p += 2;
            std.mem.writeInt(u16, buf[p..][0..2], @intCast(sni_list_len), .big);
            p += 2;
            buf[p] = 0; // host_name
            p += 1;
            std.mem.writeInt(u16, buf[p..][0..2], @intCast(host.len), .big);
            p += 2;
            @memcpy(buf[p .. p + host.len], host);
            p += host.len;
        }

        // 5. ALPN (0x0010) -> "h3"
        if (p + 9 > buf.len) return error.BufferTooSmall;
        std.mem.writeInt(u16, buf[p..][0..2], 0x0010, .big);
        p += 2;
        std.mem.writeInt(u16, buf[p..][0..2], 5, .big); // ext len
        p += 2;
        std.mem.writeInt(u16, buf[p..][0..2], 3, .big); // alpn list len
        p += 2;
        buf[p] = 2; // len of "h3"
        p += 1;
        @memcpy(buf[p .. p + 2], "h3");
        p += 2;

        // 6. signature_algorithms (0x000d)：TLS 1.3 服务端据此选择 CertificateVerify 算法
        //    证书不校验，但必须声明支持集合，否则服务端直接握手失败
        if (p + 16 > buf.len) return error.BufferTooSmall;
        const sig_algs = [_]u16{ 0x0804, 0x0401, 0x0403, 0x0503, 0x0805 }; // rsa_pss_rsae_sha256, rsa_pkcs1_sha256, ecdsa_sha256, ecdsa_sha384, rsa_pss_rsae_sha384
        std.mem.writeInt(u16, buf[p..][0..2], 0x000d, .big);
        p += 2;
        std.mem.writeInt(u16, buf[p..][0..2], @intCast(2 + sig_algs.len * 2), .big); // ext len
        p += 2;
        std.mem.writeInt(u16, buf[p..][0..2], @intCast(sig_algs.len * 2), .big); // vector len
        p += 2;
        for (sig_algs) |alg| {
            std.mem.writeInt(u16, buf[p..][0..2], alg, .big);
            p += 2;
        }

        // 7. quic_transport_parameters (0x39)
        if (local_tp.len > 0) {
            if (p + 4 + local_tp.len > buf.len) return error.BufferTooSmall;
            std.mem.writeInt(u16, buf[p..][0..2], 0x0039, .big);
            p += 2;
            std.mem.writeInt(u16, buf[p..][0..2], @intCast(local_tp.len), .big);
            p += 2;
            @memcpy(buf[p .. p + local_tp.len], local_tp);
            p += local_tp.len;
        }

        // 回填 extensions 长度
        const ext_len = p - ext_start;
        std.mem.writeInt(u16, buf[ext_len_offset..][0..2], @intCast(ext_len), .big);

        // 回填 ClientHello 长度 (不含 4 字节握手头部)
        const msg_len = p - 4;
        buf[1] = @intCast((msg_len >> 16) & 0xFF);
        buf[2] = @intCast((msg_len >> 8) & 0xFF);
        buf[3] = @intCast(msg_len & 0xFF);

        // 累加到 transcript 滚动哈希
        self.transcript.update(buf[0..p]);

        return p;
    }

    /// 解析 ServerHello 并派生 Handshake 密钥
    pub fn processServerHello(self: *QuicClientTls, sh: []const u8) !void {
        if (sh.len < 4 + 2 + 32) return error.ServerHelloTooShort;
        if (sh[0] != 0x02) return error.NotServerHello;

        // 累加 ServerHello 到 transcript 哈希
        self.transcript.update(sh);

        // 在 ServerHello 中定位 key_share extension (0x0033) 获取服务端的 X25519 公钥
        var pos: usize = 4 + 2 + 32; // 跳过 header + version + random
        if (pos >= sh.len) return error.ServerHelloMalformed;
        const session_id_len = sh[pos];
        pos += 1 + session_id_len;
        pos += 2; // cipher_suite
        pos += 1; // compression

        if (pos + 2 > sh.len) return error.ServerHelloMalformed;
        const ext_len = std.mem.readInt(u16, sh[pos..][0..2], .big);
        pos += 2;
        const ext_end = @min(sh.len, pos + ext_len);

        var server_pub_key: ?[32]u8 = null;

        while (pos + 4 <= ext_end) {
            const ext_type = std.mem.readInt(u16, sh[pos..][0..2], .big);
            const e_len = std.mem.readInt(u16, sh[pos + 2 ..][0..2], .big);
            pos += 4;
            if (pos + e_len > ext_end) break;

            if (ext_type == 0x0033) { // key_share
                const ks_data = sh[pos .. pos + e_len];
                if (ks_data.len >= 4 + 32) {
                    const group = std.mem.readInt(u16, ks_data[0..2], .big);
                    if (group == 0x001d) { // X25519
                        var spk: [32]u8 = undefined;
                        @memcpy(&spk, ks_data[4 .. 4 + 32]);
                        server_pub_key = spk;
                    }
                }
            }
            pos += e_len;
        }

        const spk = server_pub_key orelse return error.NoServerKeyShare;

        // === ECDHE 共享密钥 ===
        const shared_secret = try X25519.scalarmult(self.priv_key, spk);

        // === 派生 Handshake Secret (RFC 8446 §7.1) ===
        // Early Secret = HKDF-Extract(salt=0, IKM=0)
        const early_secret = HkdfSha256.extract(&self.zero_32, &self.zero_32);
        // Derived Secret = HKDF-Expand-Label(Early Secret, "derived", empty_hash, 32)
        const derived_secret = tls.hkdfExpandLabel(HkdfSha256, early_secret, "derived", &self.empty_hash, 32);
        // Handshake Secret = HKDF-Extract(salt=Derived, IKM=shared_secret)
        self.handshake_secret = HkdfSha256.extract(&derived_secret, &shared_secret);

        // 锁定此时的 transcript hash (ClientHello..ServerHello)
        var t_sh = self.transcript;
        var digest_sh: [32]u8 = undefined;
        t_sh.final(&digest_sh);

        // 派生 client/server handshake traffic secret
        self.c_hs_traffic = tls.hkdfExpandLabel(HkdfSha256, self.handshake_secret, "c hs traffic", &digest_sh, 32);
        self.s_hs_traffic = tls.hkdfExpandLabel(HkdfSha256, self.handshake_secret, "s hs traffic", &digest_sh, 32);

        // 派生客户端 Finished 密钥
        self.c_finished_key = tls.hkdfExpandLabel(HkdfSha256, self.c_hs_traffic, "finished", &.{}, 32);

        // === 派生 QUIC Handshake 数据面密钥 (RFC 9001 §5.1) ===
        // Client: tx = c_hs_traffic, rx = s_hs_traffic
        self.hs_tx.key = tls.hkdfExpandLabel(HkdfSha256, self.c_hs_traffic, "quic key", &.{}, 16);
        self.hs_tx.iv = tls.hkdfExpandLabel(HkdfSha256, self.c_hs_traffic, "quic iv", &.{}, 12);
        self.hs_tx.hp = tls.hkdfExpandLabel(HkdfSha256, self.c_hs_traffic, "quic hp", &.{}, 16);

        self.hs_rx.key = tls.hkdfExpandLabel(HkdfSha256, self.s_hs_traffic, "quic key", &.{}, 16);
        self.hs_rx.iv = tls.hkdfExpandLabel(HkdfSha256, self.s_hs_traffic, "quic iv", &.{}, 12);
        self.hs_rx.hp = tls.hkdfExpandLabel(HkdfSha256, self.s_hs_traffic, "quic hp", &.{}, 16);
    }

    /// 解析服务端 Handshake Flight (EE + Cert + CV + Finished) 并构建 Client Finished
    pub fn processHandshakeFlight(self: *QuicClientTls, flight: []const u8) ![]const u8 {
        // 第一遍扫描：确认 Finished (0x14) 消息已完整到达，避免分片时提前更新 transcript
        var scan_pos: usize = 0;
        var has_finished = false;
        while (scan_pos + 4 <= flight.len) {
            const m_type = flight[scan_pos];
            const m_len = (@as(usize, flight[scan_pos + 1]) << 16) | (@as(usize, flight[scan_pos + 2]) << 8) | flight[scan_pos + 3];
            if (scan_pos + 4 + m_len > flight.len) break;
            scan_pos += 4 + m_len;
            if (m_type == 0x14) {
                has_finished = true;
                break;
            }
        }
        if (!has_finished) return error.ServerFinishedNotFound;

        var pos: usize = 0;

        while (pos + 4 <= flight.len) {
            const msg_type = flight[pos];
            const msg_len = (@as(usize, flight[pos + 1]) << 16) | (@as(usize, flight[pos + 2]) << 8) | flight[pos + 3];
            if (pos + 4 + msg_len > flight.len) break;

            const msg_data = flight[pos .. pos + 4 + msg_len];

            // 1. 如果是 EncryptedExtensions (0x08)，解析其中的 QUIC transport parameters
            if (msg_type == 0x08 and msg_len >= 2) {
                var ee_pos: usize = pos + 4;
                const ee_ext_len = std.mem.readInt(u16, flight[ee_pos..][0..2], .big);
                ee_pos += 2;
                const ee_ext_end = @min(pos + 4 + msg_len, ee_pos + ee_ext_len);

                while (ee_pos + 4 <= ee_ext_end) {
                    const ext_type = std.mem.readInt(u16, flight[ee_pos..][0..2], .big);
                    const e_len = std.mem.readInt(u16, flight[ee_pos + 2 ..][0..2], .big);
                    ee_pos += 4;
                    if (ee_pos + e_len > ee_ext_end) break;

                    if (ext_type == 0x0039 or ext_type == 0xffa5) {
                        self.server_transport_params = flight[ee_pos .. ee_pos + e_len];
                    }
                    ee_pos += e_len;
                }
            }

            // 1. 如果收到 Finished (0x14)，先校验 Server Finished 的 verify_data (RFC 8446 §4.4.4)
            if (msg_type == 0x14) {
                var t_before_sf = self.transcript;
                var digest_before_sf: [32]u8 = undefined;
                t_before_sf.final(&digest_before_sf);

                const s_finished_key = tls.hkdfExpandLabel(HkdfSha256, self.s_hs_traffic, "finished", &.{}, 32);
                var expected_server_vd: [32]u8 = undefined;
                HmacSha256.create(&expected_server_vd, &digest_before_sf, &s_finished_key);

                const actual_server_vd = if (msg_data.len >= 36) msg_data[4..36] else return error.InvalidServerFinished;
                if (!std.mem.eql(u8, &expected_server_vd, actual_server_vd)) {
                    return error.TlsFinishedVerificationFailed;
                }
            }

            // 累加到 transcript 哈希
            self.transcript.update(msg_data);

            // 2. 如果收到 Finished (0x14)，握手服务端阶段结束，派生 1-RTT 密钥
            if (msg_type == 0x14) {
                var t_after_sf = self.transcript;
                var digest_after_sf: [32]u8 = undefined;
                t_after_sf.final(&digest_after_sf);

                // Master Secret = HKDF-Extract(salt=derived(Handshake Secret), IKM=0)
                const derived_hs = tls.hkdfExpandLabel(HkdfSha256, self.handshake_secret, "derived", &self.empty_hash, 32);
                self.master_secret = HkdfSha256.extract(&derived_hs, &self.zero_32);

                // 派生 1-RTT 应用流量密钥 (Client: tx = c_ap, rx = s_ap)
                self.c_ap_traffic = tls.hkdfExpandLabel(HkdfSha256, self.master_secret, "c ap traffic", &digest_after_sf, 32);
                self.s_ap_traffic = tls.hkdfExpandLabel(HkdfSha256, self.master_secret, "s ap traffic", &digest_after_sf, 32);

                self.app_tx.key = tls.hkdfExpandLabel(HkdfSha256, self.c_ap_traffic, "quic key", &.{}, 16);
                self.app_tx.iv = tls.hkdfExpandLabel(HkdfSha256, self.c_ap_traffic, "quic iv", &.{}, 12);
                self.app_tx.hp = tls.hkdfExpandLabel(HkdfSha256, self.c_ap_traffic, "quic hp", &.{}, 16);

                self.app_rx.key = tls.hkdfExpandLabel(HkdfSha256, self.s_ap_traffic, "quic key", &.{}, 16);
                self.app_rx.iv = tls.hkdfExpandLabel(HkdfSha256, self.s_ap_traffic, "quic iv", &.{}, 12);
                self.app_rx.hp = tls.hkdfExpandLabel(HkdfSha256, self.s_ap_traffic, "quic hp", &.{}, 16);

                // 构造 Client Finished 消息 (Type 0x14, Len 32, HMAC)
                self.client_finished_buf[0] = 0x14;
                self.client_finished_buf[1] = 0x00;
                self.client_finished_buf[2] = 0x00;
                self.client_finished_buf[3] = 0x20;
                var verify_data: [32]u8 = undefined;
                HmacSha256.create(&verify_data, &digest_after_sf, &self.c_finished_key);
                @memcpy(self.client_finished_buf[4..36], &verify_data);

                // 累加 Client Finished 到 transcript
                self.transcript.update(self.client_finished_buf[0..36]);

                return self.client_finished_buf[0..36];
            }

            pos += 4 + msg_len;
        }

        return error.ServerFinishedNotFound;
    }
};

test "QuicClientTls key generation and ClientHello" {
    var tls_client = try QuicClientTls.init();
    var buf: [4096]u8 = undefined;
    const len = try tls_client.buildClientHello(&buf, "192.168.2.148", &.{ 0x04, 0x04, 0x80, 0x10, 0x00, 0x00 });
    try std.testing.expect(len > 100);
    try std.testing.expectEqual(@as(u8, 0x01), buf[0]);

    // 容量守卫：过小缓冲必须报错而非越界写
    var small: [512]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, tls_client.buildClientHello(&small, "x", &.{}));
}
