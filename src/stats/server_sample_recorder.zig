//! P7 D7.1: 周期性服务端 mgmt 采样记录器（JSONL 产物）。
//!
//! 在压测运行期间按固定间隔连接 zlstack mgmt UDS 抓取 `show app-runtime-json`，
//! 校验 schema 后按行写入 JSONL 文件，停止时由主线程设置 stop 并 join。

const std = @import("std");
const time_mod = @import("time.zig");
const client = @import("server_sample_client.zig");
const sample = @import("server_sample.zig");
const swallowed = @import("../swallowed.zig");

const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
});

pub const Recorder = struct {
    allocator: std.mem.Allocator,
    socket_path: []const u8,
    output_path: []const u8,
    interval_ns: u64 = std.time.ns_per_s,
    timeout_ms: i32 = 1_500,
    stop: *std.atomic.Value(bool),
    failed: *std.atomic.Value(bool),
    samples: *std.atomic.Value(u64),

    fn writeLine(fd: i32, text: []const u8) bool {
        var off: usize = 0;
        while (off < text.len) {
            const n = c.write(fd, text[off..].ptr, text.len - off);
            if (n <= 0) return false;
            off += @intCast(n);
        }
        return true;
    }

    pub fn run(self: *Recorder) void {
        const p_z = std.fmt.allocPrintSentinel(self.allocator, "{s}", .{self.output_path}, 0) catch {
            self.failed.store(true, .release);
            return;
        };
        defer self.allocator.free(p_z);
        const fd = c.open(p_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o644));
        if (fd < 0) {
            self.failed.store(true, .release);
            return;
        }
        defer _ = c.close(fd);

        while (!self.stop.load(.acquire)) {
            const raw = client.fetchAppRuntimeJson(self.allocator, self.socket_path, self.timeout_ms) catch |err| {
                if (err == error.Timeout or err == error.ConnectFailed or err == error.ReadFailed) {
                    self.sleepInterruptible();
                    continue;
                }
                self.failed.store(true, .release);
                return;
            };
            defer self.allocator.free(raw);
            var parsed = sample.parse(self.allocator, raw) catch |err| {
                _ = err;
                self.failed.store(true, .release);
                return;
            };
            parsed.deinit(self.allocator);
            const trimmed = std.mem.trimEnd(u8, raw, "\r\n");
            if (trimmed.len == 0 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') {
                self.failed.store(true, .release);
                return;
            }
            // 注入 REALTIME 墙钟采样时间，便于与客户端 timeseries window_start/end_ns 对齐；
            // server_sample.parse 忽略未知顶层字段并解析 sample_time_ns。
            const sample_wall_ns = time_mod.wallNs();
            var ts_buf: [64]u8 = undefined;
            const ts_field = std.fmt.bufPrint(&ts_buf, "\"sample_time_ns\":{d},", .{sample_wall_ns}) catch {
                self.failed.store(true, .release);
                return;
            };
            if (!writeLine(fd, "{") or !writeLine(fd, ts_field) or !writeLine(fd, trimmed[1..]) or !writeLine(fd, "\n")) {
                self.failed.store(true, .release);
                return;
            }
            _ = self.samples.fetchAdd(1, .monotonic);
            self.sleepInterruptible();
        }
    }

    fn sleepInterruptible(self: *Recorder) void {
        var remaining = self.interval_ns;
        const step: u64 = 10 * std.time.ns_per_ms;
        while (remaining > 0 and !self.stop.load(.acquire)) {
            const chunk = @min(remaining, step);
            time_mod.sleepNs(chunk);
            remaining -= chunk;
        }
    }
};

fn runServerLoop(path: []const u8, payload: []const u8, stop: *std.atomic.Value(bool), ready: *std.atomic.Value(bool), failed: *std.atomic.Value(bool)) void {
    const sc = @cImport({
        @cInclude("sys/socket.h");
        @cInclude("sys/un.h");
        @cInclude("unistd.h");
    });
    var addr: sc.sockaddr_un = std.mem.zeroes(sc.sockaddr_un);
    if (path.len >= @sizeOf(@TypeOf(addr.sun_path))) {
        failed.store(true, .release);
        return;
    }
    addr.sun_family = sc.AF_UNIX;
    @memcpy(addr.sun_path[0..path.len], path);
    addr.sun_path[path.len] = 0;
    const sfd = sc.socket(sc.AF_UNIX, sc.SOCK_STREAM, 0);
    if (sfd < 0) {
        failed.store(true, .release);
        return;
    }
    defer _ = sc.close(sfd);
    _ = sc.unlink(addr.sun_path[0..path.len :0].ptr);
    if (sc.bind(sfd, @ptrCast(&addr), @sizeOf(sc.sockaddr_un)) != 0 or sc.listen(sfd, 8) != 0) {
        failed.store(true, .release);
        return;
    }
    ready.store(true, .release);
    var pfd = [_]sc.pollfd{.{ .fd = sfd, .events = sc.POLLIN, .revents = 0 }};
    while (!stop.load(.acquire)) {
        const pr = sc.poll(&pfd, 1, 50);
        if (pr <= 0) continue;
        const cfd = sc.accept(sfd, null, null);
        if (cfd < 0) continue;
        defer _ = sc.close(cfd);
        var buf: [128]u8 = undefined;
        _ = sc.read(cfd, &buf, buf.len);
        var off: usize = 0;
        while (off < payload.len) {
            const w = sc.write(cfd, payload[off..].ptr, payload.len - off);
            if (w <= 0) break;
            off += @intCast(w);
        }
    }
}

test "server_sample_recorder: writes periodic jsonl samples until stopped" {
    const allocator = std.testing.allocator;
    const payload = "{\"app_runtime_count\":1,\"copied_count\":1,\"truncated\":false,\"app_runtimes\":[{\"app_id\":7,\"runtime_slot\":1,\"generation\":1,\"running\":true,\"direct_tx_consumed\":5}]}\n";
    const ts = time_mod.nanoTimestamp();
    var sock_buf: [128]u8 = undefined;
    const sock_path = try std.fmt.bufPrint(&sock_buf, "/tmp/zlbench-rec-{d}.sock", .{ts});
    var out_buf: [128]u8 = undefined;
    const out_path = try std.fmt.bufPrint(&out_buf, "/tmp/zlbench-rec-{d}.jsonl", .{ts});
    defer std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), out_path) catch {
        swallowed.note(.temp_cleanup);
    };

    var stop = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    var ready = std.atomic.Value(bool).init(false);
    var server_failed = std.atomic.Value(bool).init(false);
    var server = try std.Thread.spawn(.{}, runServerLoop, .{ sock_path, payload, &stop, &ready, &server_failed });
    var server_joined = false;
    defer if (!server_joined) {
        stop.store(true, .release);
        server.join();
    };
    while (!ready.load(.acquire) and !server_failed.load(.acquire)) std.Thread.yield() catch std.atomic.spinLoopHint();
    if (server_failed.load(.acquire)) return error.TestUnexpectedResult;

    var samples = std.atomic.Value(u64).init(0);
    var recorder = Recorder{
        .allocator = allocator,
        .socket_path = sock_path,
        .output_path = out_path,
        .interval_ns = 10 * std.time.ns_per_ms,
        .stop = &stop,
        .failed = &failed,
        .samples = &samples,
    };
    var rec_thread = try std.Thread.spawn(.{}, Recorder.run, .{&recorder});
    var rec_joined = false;
    defer if (!rec_joined) {
        stop.store(true, .release);
        rec_thread.join();
    };
    var waited: usize = 0;
    while (samples.load(.monotonic) < 2 and waited < 500) : (waited += 1) time_mod.sleepNs(std.time.ns_per_ms);
    stop.store(true, .release);
    rec_thread.join();
    rec_joined = true;
    server.join();
    server_joined = true;
    try std.testing.expect(!failed.load(.acquire));
    try std.testing.expect(samples.load(.monotonic) >= 2);
    const text = try std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), out_path, allocator, .limited(4096));
    defer allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try std.testing.expect(std.mem.indexOf(u8, line, "\"app_id\":7") != null);
        try std.testing.expect(std.mem.indexOf(u8, line, "\"sample_time_ns\":") != null);
        var parsed_line = try sample.parse(allocator, line);
        defer parsed_line.deinit(allocator);
        try std.testing.expect(parsed_line.sample_time_ns > 0);
        try std.testing.expectEqual(@as(usize, 1), parsed_line.apps.len);
        line_count += 1;
    }
    try std.testing.expect(line_count >= 2);
}
