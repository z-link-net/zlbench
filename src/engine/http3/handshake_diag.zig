//! HTTP/3 QUIC/TLS 握手的可选诊断。
//! debug-print-surface: 仅由 ZLBENCH_H3_HANDSHAKE_DIAG 显式开启的 stderr 诊断输出。
const std = @import("std");
const c = @cImport({
    @cInclude("stdlib.h");
});

pub fn enabled() bool {
    const value = c.getenv("ZLBENCH_H3_HANDSHAKE_DIAG") orelse return false;
    return value[0] != 0 and value[0] != '0';
}

/// `a` 与 `b` 仅用于事件相关计数；绝不能传入 TLS 或密钥材料。
pub fn log(conn_id: usize, event: []const u8, a: u64, b: u64) void {
    if (!enabled()) return;
    std.debug.print("[H3_HANDSHAKE_DIAG] conn={d} event={s} a={d} b={d}\n", .{ conn_id, event, a, b });
}

/// 变长字段版：阻塞类事件需要同时给出连接态（cwnd / inflight / 定时器），
/// 两个 u64 说不清「为什么一个包都发不出去」。
pub fn logkv(conn_id: usize, event: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (!enabled()) return;
    std.debug.print("[H3_HANDSHAKE_DIAG] conn={d} event={s} ", .{ conn_id, event });
    std.debug.print(fmt, args);
    std.debug.print("\n", .{});
}
