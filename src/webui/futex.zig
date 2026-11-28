const std = @import("std");
pub const static = @import("static.zig");
pub const time = @import("../stats/time.zig");

const c = @cImport({
    @cInclude("sys/types.h");
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("arpa/inet.h");
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("stdlib.h");
    @cInclude("sys/time.h");
});

/// 基于 Linux futex 的 Mutex：锁竞争时线程睡眠而非自旋，高并发 API 请求下避免 CPU 空转浪费。
/// 比纯自旋锁在大规模并发下节能且吞吐稳定；临界区很短时首次仍走快速 cmpxchg 无争用路径。
/// 基于 Linux futex 的 Mutex：锁竞争时线程睡眠而非自旋，高并发 API 请求下避免 CPU 空转浪费。
/// 比纯自旋锁在大规模并发下节能且吞吐稳定；临界区很短时首次仍走快速 cmpxchg 无争用路径。
pub const FutexMutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    // 0 = unlocked, 1 = locked (fast path, no waiters), 2 = locked + contended (has waiters)

    const SPIN_HINT: u32 = 32;

    pub fn lock(self: *FutexMutex) void {
        // 快速路径：无争用直接拿锁
        if (self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) return;

        // 慢路径：有争用，先短自旋（避免一次 futex syscall 的开销），再退化为 futex wait
        var spins: u32 = 0;
        var s = self.state.load(.monotonic);
        while (true) {
            if (s == 0) {
                if (self.state.cmpxchgStrong(0, 2, .acquire, .monotonic) == null) return;
                s = self.state.load(.monotonic);
                continue;
            }
            if (spins < SPIN_HINT) {
                spins += 1;
                std.atomic.spinLoopHint();
                s = self.state.load(.monotonic);
                continue;
            }
            // 标记为 contended（若尚未标记），然后 futex wait
            if (s != 2) {
                if (self.state.cmpxchgStrong(s, 2, .monotonic, .monotonic) == null) s = 2 else {
                    s = self.state.load(.monotonic);
                    continue;
                }
            }
            _ = std.os.linux.futex(
                @ptrCast(&self.state.raw),
                .{ .cmd = .WAIT, .private = true },
                2,
                .{ .timeout = null },
                null,
                0,
            );
            s = self.state.load(.monotonic);
        }
    }

    pub fn unlock(self: *FutexMutex) void {
        const prev = self.state.swap(0, .release);
        if (prev == 2) {
            // 有等待者，唤醒一个
            _ = std.os.linux.futex(
                @ptrCast(&self.state.raw),
                .{ .cmd = .WAKE, .private = true },
                1,
                .{ .timeout = null },
                null,
                0,
            );
        }
    }
};

test "futex: Mutex and WebUI static asset validity" {
    var lock = FutexMutex{};
    lock.lock();
    lock.unlock();

    // Verify embedded SPA assets
    try std.testing.expect(static.INDEX_HTML.len > 1000);
    try std.testing.expect(std.mem.indexOf(u8, static.INDEX_HTML, "ZLBench Platform") != null);
    try std.testing.expect(std.mem.indexOf(u8, static.INDEX_HTML, "perfCanvas") != null);
    try std.testing.expect(std.mem.indexOf(u8, static.INDEX_HTML, "styles.css") != null);
    try std.testing.expect(std.mem.indexOf(u8, static.INDEX_HTML, "js/app.js") != null);
    // 拆分后的脚本与样式也必须能从嵌入表取回，否则独立二进制部署会 404。
    const runner_js = static.assetForPath("/assets/js/runner.js") orelse return error.MissingEmbeddedAsset;
    try std.testing.expect(std.mem.indexOf(u8, runner_js, "/api/status") != null);
    try std.testing.expect(static.assetForPath("/js/app.js") != null);
    try std.testing.expect(static.assetForPath("/styles.css") != null);
    try std.testing.expect(static.assetForPath("/assets/unknown.js") == null);
}
