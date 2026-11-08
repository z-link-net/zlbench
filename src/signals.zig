//! SIGINT/SIGTERM 优雅收尾（2026-10-26 评审 P1-6）。
//! 旧实现全仓零信号处理：长场景 Ctrl-C 直接掐死，报表/timeseries 一概不出。
//! handler 只做原子置位（async-signal-safe），收尾决策留在各场景循环的 tick 点：
//! run/ladder/soak 提前关闭测量窗口并照常输出**部分报表**（agg.aborted=true 标注）。
const std = @import("std");

var stop_requested = std.atomic.Value(bool).init(false);

fn onSignal(sig: std.os.linux.SIG) callconv(.c) void {
    _ = sig;
    stop_requested.store(true, .release);
}

/// 安装 SIGINT/SIGTERM 处理。第二次收到信号不再重复安装，由循环侧尽快收尾。
pub fn install() void {
    var sa = std.c.Sigaction{
        .handler = .{ .handler = &onSignal },
        .mask = std.mem.zeroes(std.c.sigset_t),
        .flags = 0,
    };
    _ = std.c.sigaction(std.c.SIG.INT, &sa, null);
    _ = std.c.sigaction(std.c.SIG.TERM, &sa, null);
}

pub fn requested() bool {
    return stop_requested.load(.acquire);
}

/// 供测试/内嵌场景复位
pub fn reset() void {
    stop_requested.store(false, .release);
}

test "signals: signals default off, set via reset/requested roundtrip" {
    try std.testing.expect(!requested());
    stop_requested.store(true, .release);
    try std.testing.expect(requested());
    reset();
    try std.testing.expect(!requested());
}
