//! 远端执行原语的唯一实现（2026-10-26 评审 P2-13 收口）。
//! 此前 cluster 与 capacity 各有一套 "拼命令 → ssh → 失败处理" 逻辑：capacity 那套
//! 忘了转义直接导致 P0 注入，两套失败处理又各自丢 stderr 导致 P1-3 无因可查。
//! 本模块只负责传输与引号，不关心场景语义；cluster/capacity 必须经由此处下发命令。
const std = @import("std");
const time = @import("../stats/time.zig");
const os_paths = @import("../os_paths.zig");
const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("errno.h");
});

// Set once at process entry so SSH subprocesses see the controller's agent and environment.
pub var controller_environ: std.process.Environ = .empty;

/// URL 会落到远端 shell 命令行，先做白名单收口；不在白名单一律拒绝（fail-closed）。
pub fn isSafeUrlForShell(s: []const u8) bool {
    if (s.len == 0 or s.len > 2048) return false;
    for (s) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == ':' or ch == '/' or ch == '.' or ch == '-' or ch == '_' or
            ch == '?' or ch == '#' or ch == '[' or ch == ']' or ch == '@' or
            ch == '%' or ch == '=' or ch == '&' or ch == '+' or ch == '~' or ch == ',';
        if (!ok) return false;
    }
    return true;
}

pub const SshOpts = struct {
    host_key_policy: []const u8 = "no",
    cancel_requested: ?*const std.atomic.Value(bool) = null,
    timeout_s: ?u16 = null,
    stderr_observer: ?StderrObserver = null,
    clock_observer: ?ClockObserver = null,
};

pub const StderrObserver = struct {
    ctx: *anyopaque,
    prefix: []const u8,
    on_line: *const fn (*anyopaque, []const u8) void,
};

pub const ClockObserver = struct {
    ctx: *anyopaque,
    on_send: *const fn (*anyopaque) void,
    on_reply: *const fn (*anyopaque, u64) void,
    on_timeout: *const fn (*anyopaque) void,
};

const clock_ready = "ZLBENCH_CLOCK_READY";
const clock_reply = "ZLBENCH_CLOCK_REPLY ";
const clock_watcher = "printf 'ZLBENCH_CLOCK_READY\\n' >&2; " ++
    "while IFS= read -r request <&3; do " ++
    "case \"$request\" in clock-[0-9]*) stamp=$(date +%s%N) && " ++
    "printf 'ZLBENCH_CLOCK_REPLY %s %s\\n' \"$request\" \"$stamp\" >&2;; esac; done; ";

/// 只接受 ssh 合法取值；未知值回落 "no"（保持历史行为，不让拼写错误变成连不上）
pub fn normalizeHostKeyPolicy(policy: []const u8) []const u8 {
    const known = [_][]const u8{ "no", "accept-new", "yes", "strict" };
    for (known) |k| if (std.mem.eql(u8, k, policy)) return policy;
    return "no";
}

/// 通过 SSH 执行远端命令并收集 stdout/stderr
pub fn execSsh(
    allocator: std.mem.Allocator,
    bind_ip: ?[]const u8,
    host: []const u8,
    remote_cmd: []const u8,
    opts: SshOpts,
) !std.process.RunResult {
    var threaded = std.Io.Threaded.init(allocator, .{ .environ = controller_environ });
    defer threaded.deinit();
    const io = threaded.io();

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);

    try argv.append(allocator, os_paths.bin_ssh);
    if (bind_ip) |bip| {
        if (bip.len > 0) {
            try argv.append(allocator, "-b");
            try argv.append(allocator, bip);
        }
    }
    try argv.append(allocator, "-o");
    try argv.append(allocator, "ConnectTimeout=10");
    try argv.append(allocator, "-o");
    try argv.append(allocator, "BatchMode=yes");
    try argv.append(allocator, "-o");
    var hk_buf: [40]u8 = undefined;
    const hk_arg = std.fmt.bufPrint(&hk_buf, "StrictHostKeyChecking={s}", .{normalizeHostKeyPolicy(opts.host_key_policy)}) catch "StrictHostKeyChecking=no";
    try argv.append(allocator, hk_arg);
    try argv.append(allocator, host);
    if (opts.cancel_requested) |cancel| {
        // Reserve SSH stdin for lifetime control. EOF also stops work if the controller disappears.
        const controlled_cmd = try std.fmt.allocPrint(allocator, "exec 3<&0; {s} </dev/null & run_pid=$!; " ++
            "({s}kill -TERM \"$run_pid\" 2>/dev/null || :) & watch_pid=$!; " ++
            "wait \"$run_pid\"; status=$?; kill \"$watch_pid\" 2>/dev/null || :; " ++
            "wait \"$watch_pid\" 2>/dev/null || :; exit \"$status\"", .{
            remote_cmd, if (opts.clock_observer != null) clock_watcher else "read -r line <&3 || :; ",
        });
        defer allocator.free(controlled_cmd);
        try argv.append(allocator, controlled_cmd);
        return runCancelableObserved(allocator, io, argv.items, cancel, .close_stdin, 10 * 1024 * 1024, 10 * 1024 * 1024, opts.stderr_observer, opts.clock_observer);
    }
    try argv.append(allocator, remote_cmd);

    return std.process.run(allocator, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(10 * 1024 * 1024),
        .stderr_limit = .limited(10 * 1024 * 1024),
        .timeout = if (opts.timeout_s) |seconds|
            (std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } }).toDeadline(io)
        else
            .none,
    });
}

pub const CancelAction = enum { signal, close_stdin };

pub fn runCancelable(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    cancel: *const std.atomic.Value(bool),
    action: CancelAction,
    stdout_limit: usize,
    stderr_limit: usize,
) !std.process.RunResult {
    return runCancelableObserved(allocator, io, argv, cancel, action, stdout_limit, stderr_limit, null, null);
}

fn runCancelableObserved(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    cancel: *const std.atomic.Value(bool),
    action: CancelAction,
    stdout_limit: usize,
    stderr_limit: usize,
    observer: ?StderrObserver,
    clock_observer: ?ClockObserver,
) !std.process.RunResult {
    if (cancel.load(.acquire)) return error.Canceled;
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = if (action == .close_stdin) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var storage: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(allocator, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    var stderr_log: std.ArrayListUnmanaged(u8) = .empty;
    defer stderr_log.deinit(allocator);
    var clock = if (clock_observer) |watch| ClockStream{ .observer = watch } else null;
    if (clock != null) {
        if (child.stdin) |stdin| {
            const flags = c.fcntl(stdin.handle, c.F_GETFL);
            if (flags < 0 or c.fcntl(stdin.handle, c.F_SETFL, flags | c.O_NONBLOCK) < 0) clock = null;
        }
    }

    var drain_deadline: ?u64 = null;
    while (true) {
        if (drain_deadline) |deadline| {
            if (time.nanoTimestamp() >= deadline) return error.Canceled;
        } else if (cancel.load(.acquire)) {
            switch (action) {
                .signal => if (child.id) |pid| {
                    _ = std.c.kill(pid, std.c.SIG.TERM);
                },
                .close_stdin => {
                    child.stdin.?.close(io);
                    child.stdin = null;
                },
            }
            drain_deadline = time.nanoTimestamp() + 7_000_000_000;
        }
        if (clock) |*stream| {
            if (child.stdin) |stdin| stream.sendIfDue(stdin);
        }

        const eof = blk: {
            reader.fill(64, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch |err| switch (err) {
                error.EndOfStream => break :blk true,
                error.Timeout => break :blk false,
                else => return err,
            };
            break :blk false;
        };
        if (observer != null or clock != null) {
            try drainObservedStderr(allocator, reader.reader(1), &stderr_log, observer, if (clock) |*stream| stream else null, stderr_limit, eof);
        }
        if (reader.reader(0).bufferedLen() > stdout_limit or reader.reader(1).bufferedLen() > stderr_limit - stderr_log.items.len) return error.StreamTooLong;
        if (eof) break;
    }
    try reader.checkAnyError();
    const term = try child.wait(io);

    const stdout = try reader.toOwnedSlice(0);
    errdefer allocator.free(stdout);
    return .{ .term = term, .stdout = stdout, .stderr = if (observer != null or clock != null) try stderr_log.toOwnedSlice(allocator) else try reader.toOwnedSlice(1) };
}

const ClockStream = struct {
    observer: ClockObserver,
    ready: bool = false,
    sequence: u64 = 0,
    pending: bool = false,
    missed: usize = 0,
    next_probe_ns: u64 = 0,

    fn deferProbe(self: *ClockStream, now: u64) void {
        self.pending = false;
        self.missed +|= 1;
        self.observer.on_timeout(self.observer.ctx);
        const exponent: u6 = @intCast(@min(self.missed - 1, 4));
        self.next_probe_ns = now + (@as(u64, 3_000_000_000) << exponent);
    }

    fn sendIfDue(self: *ClockStream, stdin: std.Io.File) void {
        const now = time.nanoTimestamp();
        if (!self.ready or now < self.next_probe_ns) return;
        if (self.pending) {
            self.deferProbe(now);
            return;
        }
        self.sequence += 1;
        var buf: [32]u8 = undefined;
        const request = std.fmt.bufPrint(&buf, "clock-{d}\n", .{self.sequence}) catch return;
        self.observer.on_send(self.observer.ctx);
        // A frame fits within PIPE_BUF, so a nonblocking write either fits
        // completely or reports backpressure without delaying cancellation.
        const sent = c.write(stdin.handle, request.ptr, request.len);
        if (sent < 0 or @as(usize, @intCast(sent)) != request.len) {
            if (sent < 0 and std.c._errno().* == c.EPIPE) self.ready = false;
            self.deferProbe(now);
            return;
        }
        self.next_probe_ns = now + 3_000_000_000;
        self.pending = true;
    }

    fn receive(self: *ClockStream, line: []const u8) bool {
        if (std.mem.eql(u8, line, clock_ready)) {
            self.ready = true;
            return true;
        }
        if (!std.mem.startsWith(u8, line, clock_reply)) return false;
        var fields = std.mem.splitScalar(u8, line[clock_reply.len..], ' ');
        const key = fields.next() orelse return true;
        const stamp = fields.next() orelse return true;
        if (fields.next() != null or !std.mem.startsWith(u8, key, "clock-")) return true;
        const sequence = std.fmt.parseInt(u64, key["clock-".len..], 10) catch return true;
        const wall_ns = std.fmt.parseInt(u64, stamp, 10) catch return true;
        if (self.pending and sequence == self.sequence) {
            self.pending = false;
            self.missed = 0;
            self.observer.on_reply(self.observer.ctx, wall_ns);
        }
        return true;
    }
};

test "remote_exec: SSH clock replies must match the active request" {
    const Capture = struct {
        stamp: u64 = 0,
        fn ignore(_: *anyopaque) void {}
        fn reply(ctx: *anyopaque, stamp: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.stamp = stamp;
        }
    };
    var capture: Capture = .{};
    var stream: ClockStream = .{ .observer = .{
        .ctx = &capture,
        .on_send = Capture.ignore,
        .on_reply = Capture.reply,
        .on_timeout = Capture.ignore,
    }, .sequence = 2, .pending = true };
    try std.testing.expect(stream.receive("ZLBENCH_CLOCK_READY"));
    for (0..4) |_| stream.deferProbe(1_000_000_000);
    try std.testing.expect(stream.ready);
    try std.testing.expectEqual(@as(u64, 25_000_000_000), stream.next_probe_ns);
    stream.pending = true;
    try std.testing.expect(stream.receive("ZLBENCH_CLOCK_REPLY clock-1 99"));
    try std.testing.expectEqual(@as(u64, 0), capture.stamp);
    try std.testing.expect(stream.receive("ZLBENCH_CLOCK_REPLY clock-2 200"));
    try std.testing.expectEqual(@as(u64, 200), capture.stamp);
    try std.testing.expectEqual(@as(usize, 0), stream.missed);
    try std.testing.expect(!stream.pending);
}

fn drainObservedStderr(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    stderr_log: *std.ArrayListUnmanaged(u8),
    observer: ?StderrObserver,
    clock: ?*ClockStream,
    limit: usize,
    eof: bool,
) !void {
    const buffered = reader.buffered();
    var offset: usize = 0;
    while (std.mem.indexOfScalarPos(u8, buffered, offset, '\n')) |end| {
        const line = std.mem.trimEnd(u8, buffered[offset..end], "\r");
        if (clock) |stream| {
            if (stream.receive(line)) {
                offset = end + 1;
                continue;
            }
        }
        if (observer != null and std.mem.startsWith(u8, line, observer.?.prefix)) {
            const stream = observer.?;
            stream.on_line(stream.ctx, line[stream.prefix.len..]);
        } else {
            const raw = buffered[offset .. end + 1];
            if (raw.len > limit - stderr_log.items.len) return error.StreamTooLong;
            try stderr_log.appendSlice(allocator, raw);
        }
        offset = end + 1;
    }
    if (eof) {
        const remainder = buffered[offset..];
        if (remainder.len > limit - stderr_log.items.len) return error.StreamTooLong;
        try stderr_log.appendSlice(allocator, remainder);
        offset = buffered.len;
    }
    reader.toss(offset);
}

pub fn appendNum(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const s = try std.fmt.allocPrint(allocator, fmt, args);
    defer allocator.free(s);
    try buf.appendSlice(allocator, s);
}

/// 单引号包裹 + `'` → `'\''`：headers/data 可能含任意字节，必须做 shell 转义，
/// 不能依赖 URL 白名单（白名单只覆盖 URL）。
pub fn appendShellArg(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try buf.append(allocator, ' ');
    try buf.append(allocator, '\'');
    for (s) |ch| {
        if (ch == '\'') {
            try buf.appendSlice(allocator, "'\\''");
        } else {
            try buf.append(allocator, ch);
        }
    }
    try buf.append(allocator, '\'');
}

/// 远端失败时把 exit 码 + stderr 前 200 字节提回上层报表。
/// stderr 被静默丢弃过一次事故：整场 FAIL 查不出原因，只能人肉逐层 ssh 复现。
pub fn diagnostics(allocator: std.mem.Allocator, res: std.process.RunResult, fallback: []const u8) ?[]u8 {
    const exit: u16 = switch (res.term) {
        .exited => |code| code,
        else => 255,
    };
    const err = std.mem.trim(u8, res.stderr, " \t\r\n");
    const head = err[0..@min(err.len, 200)];
    if (head.len == 0) {
        return std.fmt.allocPrint(allocator, "{s} (exit={d})", .{ fallback, exit }) catch null;
    }
    return std.fmt.allocPrint(allocator, "{s} (exit={d}): {s}", .{ fallback, exit, head }) catch null;
}

/// 变长参数列表：登记原始 token，渲染时统一转义。调用方不再手写引号，
/// 也就不再出现"某个参数忘了加引号"这类漂移（P0-1 根因）。
pub const Argv = struct {
    allocator: std.mem.Allocator,
    tokens: std.ArrayListUnmanaged([]const u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) Argv {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Argv) void {
        for (self.tokens.items) |t| self.allocator.free(t);
        self.tokens.deinit(self.allocator);
    }

    pub fn add(self: *Argv, s: []const u8) !void {
        try self.tokens.append(self.allocator, try self.allocator.dupe(u8, s));
    }

    pub fn addFmt(self: *Argv, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.allocPrint(self.allocator, fmt, args);
        errdefer self.allocator.free(s);
        try self.tokens.append(self.allocator, s);
    }
};

pub const CommandSpec = struct {
    timeout_s: u64,
    remote_bin: []const u8,
    subcmd: []const u8,
};

/// 渲染成 `timeout N '<bin>' <subcmd> '<arg>'...`；所有可变部分都经 appendShellArg。
pub fn renderCommand(allocator: std.mem.Allocator, spec: CommandSpec, argv: *const Argv) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    try appendNum(&buf, allocator, "timeout {d}", .{spec.timeout_s});
    try appendShellArg(&buf, allocator, spec.remote_bin);
    try appendShellArg(&buf, allocator, spec.subcmd);
    for (argv.tokens.items) |tok| try appendShellArg(&buf, allocator, tok);
    return buf.toOwnedSlice(allocator);
}

test "remote_exec: isSafeUrlForShell whitelist rejects shell metacharacters" {
    try std.testing.expect(isSafeUrlForShell("http://10.0.0.1:8080/a?b=1&c=2#x"));
    for ([_][]const u8{ "", "http://x/`;id`", "http://x/;rm -rf /", "http://x/$(id)", "http://x/a b", "http://x/'q'" }) |bad| {
        try std.testing.expect(!isSafeUrlForShell(bad));
    }
    const huge = try std.testing.allocator.alloc(u8, 2049);
    defer std.testing.allocator.free(huge);
    @memset(huge, 'a');
    try std.testing.expect(!isSafeUrlForShell(huge));
}

test "remote_exec: Argv renders every token quoted, embedded single quote escaped" {
    const a = std.testing.allocator;
    var argv = Argv.init(a);
    defer argv.deinit();
    try argv.add("-c");
    try argv.addFmt("{d}", .{2000});
    try argv.add("--header");
    try argv.add("X-I:t'1");
    const cmd = try renderCommand(a, .{ .timeout_s = 90, .remote_bin = "/usr/local/bin/zlbench", .subcmd = "run" }, &argv);
    defer a.free(cmd);
    try std.testing.expectEqualStrings(
        "timeout 90 '/usr/local/bin/zlbench' 'run' '-c' '2000' '--header' 'X-I:t'\\''1'",
        cmd,
    );
}

test "remote_exec: diagnostics carries exit code and truncated stderr" {
    const a = std.testing.allocator;
    var res = std.process.RunResult{ .term = .{ .exited = 3 }, .stdout = "", .stderr = "" };
    const d1 = diagnostics(a, res, "ssh failed") orelse return error.DiagMissing;
    defer a.free(d1);
    try std.testing.expectEqualStrings("ssh failed (exit=3)", d1);

    var long: [400]u8 = undefined;
    @memset(&long, 'x');
    res.stderr = long[0..400];
    const d2 = diagnostics(a, res, "boom") orelse return error.DiagMissing;
    defer a.free(d2);
    try std.testing.expectEqual(@as(usize, 4 + 9 + 2 + 200), d2.len);
}

test "remote_exec: normalizeHostKeyPolicy keeps ssh vocabulary and falls back on typos" {
    for ([_][]const u8{ "no", "accept-new", "yes", "strict" }) |k| {
        try std.testing.expectEqualStrings(k, normalizeHostKeyPolicy(k));
    }
    try std.testing.expectEqualStrings("no", normalizeHostKeyPolicy("yes; rm -rf /"));
    try std.testing.expectEqualStrings("no", normalizeHostKeyPolicy(""));
}

test "remote_exec: streaming telemetry preserves diagnostics and the final stdout" {
    const allocator = std.testing.allocator;
    const Capture = struct {
        lines: usize = 0,
        fn onLine(ctx: *anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const expected = if (self.lines == 0) "phase" else "sample";
            if (std.mem.eql(u8, line, expected)) self.lines += 1;
        }
    };
    var capture: Capture = .{};
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const cancel: std.atomic.Value(bool) = .init(false);
    const shell = "printf 'notice\\nFRAME pha' >&2; sleep 0.03; printf 'se\\nFRAME sample\\ntail' >&2; printf 'report\\n'";
    const result = try runCancelableObserved(allocator, threaded.io(), &.{ os_paths.bin_sh, "-c", shell }, &cancel, .signal, 1024, 1024, .{
        .ctx = &capture,
        .prefix = "FRAME ",
        .on_line = Capture.onLine,
    }, null);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expect(result.term == .exited and result.term.exited == 0);
    try std.testing.expectEqualStrings("report\n", result.stdout);
    try std.testing.expectEqualStrings("notice\ntail", result.stderr);
    try std.testing.expectEqual(@as(usize, 2), capture.lines);
}
