//! 高性能单调纳秒时钟与高精度休眠（走 libc/vDSO）。
const std = @import("std");

/// 高性能单调纳秒时间戳与高精度休眠。
///
/// 必须走 libc（glibc 会用 vDSO 直接读时钟页），不能用
/// `std.os.linux.clock_gettime` —— 后者是裸 syscall，在 sendmmsg/recvmmsg
/// 每包记录时间戳的热路径上实测占压测进程 5.8% CPU，并把
/// `ktime_get_ts64` / `__x64_sys_clock_gettime` 顶进 perf 前几名。
/// 本模块只被 link_libc 的二进制编译（见 build.zig）。
pub fn nanoTimestamp() u64 {
    return readClock(.MONOTONIC);
}

pub fn threadCpuNs() u64 {
    return readClock(.THREAD_CPUTIME_ID);
}

inline fn readClock(clock: std.c.clockid_t) u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(clock, &ts) != 0) return 0;
    const sec = if (@hasField(std.c.timespec, "sec")) ts.sec else ts.tv_sec;
    const nsec = if (@hasField(std.c.timespec, "nsec")) ts.nsec else ts.tv_nsec;
    return @as(u64, @intCast(sec)) * 1_000_000_000 + @as(u64, @intCast(nsec));
}

/// 墙钟（CLOCK_REALTIME）纳秒时间戳。
/// 仅用于**跨机时间对齐**（分布式启动栅栏），禁止用于延迟测量——墙钟会被
/// NTP 步进/回拨，且跨机器可比。`nanoTimestamp()` 是 CLOCK_MONOTONIC，
/// 两台机器的基准不同，不能拿来做 barrier。
pub fn wallNs() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0) return 0;
    const sec = if (@hasField(std.c.timespec, "sec")) ts.sec else ts.tv_sec;
    const nsec = if (@hasField(std.c.timespec, "nsec")) ts.nsec else ts.tv_nsec;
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
