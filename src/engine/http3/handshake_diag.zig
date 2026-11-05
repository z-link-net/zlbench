//! Opt-in diagnostics for the HTTP/3 QUIC/TLS handshake.
const std = @import("std");
const c = @cImport({
    @cInclude("stdlib.h");
});

pub fn enabled() bool {
    const value = c.getenv("ZLBENCH_H3_HANDSHAKE_DIAG") orelse return false;
    return value[0] != 0 and value[0] != '0';
}

/// `a` and `b` are event-specific counters only; never pass TLS or key material.
pub fn log(conn_id: usize, event: []const u8, a: u64, b: u64) void {
    if (!enabled()) return;
    std.debug.print("[H3_HANDSHAKE_DIAG] conn={d} event={s} a={d} b={d}\n", .{ conn_id, event, a, b });
}
