//! 原生 zlquic 客户端回调：TLS 握手推进、HTTP/3 流接收与关闭处理。
const std = @import("std");
const http3 = @import("../http3.zig");
const handshake_diag = @import("handshake_diag.zig");
const swallowed = @import("../../swallowed.zig");

const Http3Conn = http3.Http3Conn;
const zlquic = http3.zlquic;
const NativeConnection = zlquic.engine.connection.NativeConnection;
const CryptoLevel = zlquic.engine.connection.CryptoLevel;
const transport_params = zlquic.engine.transport_params;

pub fn onCryptoData(ctx: ?*anyopaque, conn: *NativeConnection, level: CryptoLevel, data: []const u8) anyerror!void {
    const self: *Http3Conn = @ptrCast(@alignCast(ctx orelse return));
    switch (level) {
        .initial => {
            handshake_diag.log(self.id, "recv_server_hello", data.len, 0);
            try self.tls.processServerHello(data);
            handshake_diag.log(self.id, "server_key_share_group", self.tls.last_server_group, 0);
            try conn.installHandshakeKeys(
                self.tls.hs_rx.key,
                self.tls.hs_rx.iv,
                self.tls.hs_rx.hp,
                self.tls.hs_tx.key,
                self.tls.hs_tx.iv,
                self.tls.hs_tx.hp,
            );
        },
        .handshake => {
            const client_fin = self.tls.processHandshakeFlight(data) catch |err| switch (err) {
                error.ServerFinishedNotFound => return,
                else => return err,
            };
            if (self.tls.server_transport_params) |stp| {
                const decoded = try transport_params.decodeServer(self.allocator, stp);
                conn.applyPeerTransportParams(decoded);
            }
            try conn.submitCryptoData(.handshake, client_fin);
            try conn.installAppKeys(
                self.tls.s_ap_traffic,
                self.tls.c_ap_traffic,
                self.tls.app_rx.key,
                self.tls.app_rx.iv,
                self.tls.app_rx.hp,
                self.tls.app_tx.key,
                self.tls.app_tx.iv,
                self.tls.app_tx.hp,
            );
            handshake_diag.log(self.id, "client_finished_submitted", client_fin.len, 0);
        },
        .application => {
            // 后握手 CRYPTO（NewSessionTicket 等）：解析并缓存票据，失败不杀连接。
            self.tls.processPostHandshakeCrypto(data) catch {
                swallowed.note(.post_handshake_crypto);
            };
        },
    }
}

pub fn onStreamData(ctx: ?*anyopaque, _: *NativeConnection, stream_id: i64, data: []const u8, fin: bool) anyerror!void {
    const self: *Http3Conn = @ptrCast(@alignCast(ctx orelse return));

    // 服务器发起的单向流（奇数流、2 位流类型已置位）：QPACK 编码器/解码器或控制流。
    if ((stream_id & 0x02) != 0) {
        if (data.len > 0) {
            var pos: usize = 0;
            if (!self.qpack_encoder_stream_first_byte and self.qpack_encoder_stream_id < 0 and data[0] == 0x02) {
                self.qpack_encoder_stream_id = stream_id;
                self.qpack_encoder_stream_first_byte = true;
                pos = 1;
            }
            if (self.qpack_encoder_stream_id == stream_id and pos < data.len) {
                _ = self.qpack_dyn_table.feedEncoderStream(data[pos..], self.allocator) catch {
                    swallowed.note(.qpack_feed);
                };
            }
        }
        return;
    }

    const slot = self.findActiveSlot(stream_id) orelse return;
    if (self.metrics) |m| {
        if (data.len > 0) {
            slot.recv_offset += data.len;
        }
        const status = slot.response.feedWithDyn(data, fin, self.allocator, &self.qpack_dyn_table) catch {
            self.completeStream(slot, 0, m);
            return;
        };
        if (fin) {
            self.completeStream(slot, status orelse 0, m);
        }
    }
}

pub fn onHandshakeDone(ctx: ?*anyopaque, _: *NativeConnection) void {
    const self: *Http3Conn = @ptrCast(@alignCast(ctx orelse return));
    handshake_diag.log(self.id, "handshake_done_frame", 0, 0);
}

pub fn onClose(ctx: ?*anyopaque, _: *NativeConnection) void {
    const self: *Http3Conn = @ptrCast(@alignCast(ctx orelse return));
    self.peer_closed = true;
}
