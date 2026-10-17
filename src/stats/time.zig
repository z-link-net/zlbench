const std = @import("std");

/// 高性能单调纳秒时间戳与高精度休眠
pub fn nanoTimestamp() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.MONOTONIC, &ts);
    const sec = if (@hasField(std.os.linux.timespec, "sec")) ts.sec else ts.tv_sec;
    const nsec = if (@hasField(std.os.linux.timespec, "nsec")) ts.nsec else ts.tv_nsec;
    return @as(u64, @intCast(sec)) * 1_000_000_000 + @as(u64, @intCast(nsec));
}

pub fn sleepNs(ns: u64) void {
    const sec: isize = @intCast(ns / 1_000_000_000);
    const nsec: isize = @intCast(ns % 1_000_000_000);
    var req: std.os.linux.timespec = undefined;
    if (@hasField(std.os.linux.timespec, "sec")) {
        req.sec = sec;
        req.nsec = nsec;
    } else {
        req.tv_sec = sec;
        req.tv_nsec = nsec;
    }
    _ = std.os.linux.nanosleep(&req, null);
}
