//! 原生 zlquic 客户端连接建立与 HTTP/3 控制/QPACK 单向流。
const std = @import("std");
const http3 = @import("../http3.zig");
const callbacks = @import("callbacks.zig");
const handshake_diag = @import("handshake_diag.zig");

const Http3Conn = http3.Http3Conn;
const metrics = http3.metrics;
const quic_tls = http3.quic_tls;
const zlquic = http3.zlquic;
const NativeConnection = zlquic.engine.connection.NativeConnection;
const ConnectionId = zlquic.engine.trait.ConnectionId;
const RemoteAddr = zlquic.engine.trait.RemoteAddr;
const transport_params = zlquic.engine.transport_params;

fn remoteAddrFromStorage(sa: *const http3.c.sockaddr_storage) RemoteAddr {
    if (sa.ss_family == http3.c.AF_INET) {
        const sin: *const http3.c.sockaddr_in = @ptrCast(@alignCast(sa));
        return .{ .ip = sin.sin_addr.s_addr, .port = std.mem.bigToNative(u16, sin.sin_port) };
    }
    return .{ .ip = 0x7f000001, .port = 443 };
}

pub fn initNativeClient(self: *Http3Conn, m: *metrics.WorkerMetrics) !void {
    _ = m;
    var dcid_bytes: [8]u8 = undefined;
    var scid_bytes: [8]u8 = undefined;
    try quic_tls.fillRandom(&dcid_bytes);
    try quic_tls.fillRandom(&scid_bytes);
    const dcid = ConnectionId.init(&dcid_bytes);
    const scid = ConnectionId.init(&scid_bytes);

    self.tls = try quic_tls.QuicClientTls.initBare();
    self.tls.alpn = "h3";
    self.tls.verify_tls = self.verify_tls;
    self.tls.ca_file = self.ca_file;
    self.tls.policy.allow_mldsa = self.allow_mldsa;
    self.tls.policy.crl_file = self.crl_file;
    self.tls.peer_name = self.host;

    const conn = try NativeConnection.initClient(
        self.allocator,
        scid,
        dcid,
        remoteAddrFromStorage(&self.target_addr),
        self.crypto_prov.provider(),
        .{
            .ctx = self,
            .on_crypto_data = callbacks.onCryptoData,
            .on_stream_data = callbacks.onStreamData,
            .on_handshake_done = callbacks.onHandshakeDone,
            .on_close = callbacks.onClose,
        },
        @intCast(http3.time.nanoTimestamp()),
        .cubic,
    );
    errdefer conn.deinit();

    var tp_buf: [256]u8 = undefined;
    const tp_bytes = try transport_params.encodeClient(&tp_buf, .{}, scid);
    var ch_buf: [2048]u8 = undefined;
    const ch_len = try self.tls.buildClientHello(&ch_buf, self.host, tp_bytes);
    try conn.submitCryptoData(.initial, ch_buf[0..ch_len]);

    self.conn = conn;
}

const control_payload = [_]u8{ 0x00, 0x04, 0x0a, 0x01, 0x50, 0x00, 0x07, 0x00, 0x06, 0x80, 0x00, 0x40, 0x00 };
/// QPACK_MAX_TABLE_CAPACITY=0：用于与严格服务端（nginx/quic-go）互操作排查。
const control_payload_cap0 = [_]u8{ 0x00, 0x04, 0x09, 0x01, 0x00, 0x07, 0x00, 0x06, 0x80, 0x00, 0x40, 0x00 };
const encoder_payload = [_]u8{0x02};
const decoder_payload = [_]u8{0x03};
const control_payloads = [_][]const u8{ &control_payload, &encoder_payload, &decoder_payload };
const control_payloads_cap0 = [_][]const u8{ &control_payload_cap0, &encoder_payload, &decoder_payload };

fn qpackCapZero() bool {
    const v = std.c.getenv("ZLBENCH_H3_QPACK_CAP0") orelse return false;
    return v[0] != 0 and v[0] != '0';
}

pub fn openControlStreams(self: *Http3Conn, _: *metrics.WorkerMetrics) void {
    const conn = self.conn orelse return;
    if (self.control_streams_opened) return;
    const payloads = if (qpackCapZero()) control_payloads_cap0[0..] else control_payloads[0..];
    for (payloads, 0..) |payload, i| {
        if (self.control_stream_ids[i] < 0) {
            const id = conn.openUniStream() catch |err| {
                handshake_diag.log(self.id, "control_open_uni_failed", @intCast(i), @intFromError(err));
                return;
            };
            self.control_stream_ids[i] = id;
        }
        if (self.control_stream_offsets[i] < payload.len) {
            conn.sendStreamDataStatic(self.control_stream_ids[i], payload, false) catch |err| {
                handshake_diag.log(self.id, "control_send_stalled", @intCast(i), @intFromError(err));
                return;
            };
            self.control_stream_offsets[i] = payload.len;
        }
    }
    self.control_streams_opened = true;
}
