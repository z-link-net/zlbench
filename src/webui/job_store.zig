//! 任务历史落盘（评审 P2-9）。
//!
//! 此前 `/api/v1/jobs` 的历史只活在内存：ui 进程一重启（或被 systemd 拉起、
//! 崩溃自愈）就全丢，面板看不到"昨晚那一次到底跑没跑、判的是 PASS 还是 FAIL"。
//! 长跑场景更狠的一条：异步任务跑到一半进程被杀，内存里连个 FAILED 痕迹都不留。
//!
//! 口径：
//! - append-only JSONL，一行一个任务状态快照；写失败只 WARN，
//!   绝不中断压测——磁盘满不是让被测系统背锅的理由。
//! - 超过 ROTATE_BYTES 触发压缩，只保留最近 KEEP_LINES 行（cron 环境不会无限长）。
//! - 启动时回放尾部记录恢复历史；非终态（QUEUED/RUNNING）落成为 FAILED：
//!   进程已经没了，那条任务事实上就是没跑完，不能显示成"还在跑"。

const std = @import("std");
const time = @import("../stats/time.zig");
const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("stdlib.h");
});

pub const DEFAULT_PATH = "zlbench_jobs.jsonl";
/// 与 webui 的 MAX_JOBS 对齐：恢复太多也没地方放
pub const MAX_RESTORE: usize = 32;
/// 压缩后保留的行数上限，以及触发压缩的字节上限
pub const KEEP_LINES: usize = 512;
pub const ROTATE_BYTES: u64 = 1 << 20;

pub const Status = enum {
    QUEUED,
    RUNNING,
    COMPLETED,
    FAILED,

    pub fn asString(self: Status) []const u8 {
        return switch (self) {
            .QUEUED => "QUEUED",
            .RUNNING => "RUNNING",
            .COMPLETED => "COMPLETED",
            .FAILED => "FAILED",
        };
    }
};

pub const Record = struct {
    job_id: []const u8 = "",
    project: []const u8 = "",
    target_url: []const u8 = "",
    scenario: []const u8 = "",
    status: Status = .COMPLETED,
    sla_pass: bool = false,
    concurrency: usize = 0,
    duration_s: f64 = 0,
    qps: f64 = 0,
    p50_ms: f64 = 0,
    p90_ms: f64 = 0,
    p99_ms: f64 = 0,
    errors: u64 = 0,
    total_requests: u64 = 0,
    elapsed_s: f64 = 0,
    created_at_s: i64 = 0,
};

const hex_digits = "0123456789abcdef";

/// JSON 字符串转义。target_url / project 都是用户输入，含 `"` 或反斜杠时
/// 必须能原样读回——不转义会让整行 JSON 报废，进而整份历史下次启动读不出来。
fn escapeInto(dest: []u8, src: []const u8) ![]const u8 {
    var n: usize = 0;
    for (src) |ch| {
        const rep: ?[]const u8 = switch (ch) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => null,
        };
        if (rep) |r| {
            if (n + r.len > dest.len) return error.NoSpaceLeft;
            @memcpy(dest[n .. n + r.len], r);
            n += r.len;
        } else if (ch < 0x20) {
            if (n + 6 > dest.len) return error.NoSpaceLeft;
            dest[n] = '\\';
            dest[n + 1] = 'u';
            dest[n + 2] = '0';
            dest[n + 3] = '0';
            dest[n + 4] = hex_digits[(ch >> 4) & 0xf];
            dest[n + 5] = hex_digits[ch & 0xf];
            n += 6;
        } else {
            if (n + 1 > dest.len) return error.NoSpaceLeft;
            dest[n] = ch;
            n += 1;
        }
    }
    return dest[0..n];
}

/// 单行序列化（纯函数，便于单测）。缓冲不足一律报错，**不截断**：
/// 半行 JSONL 会污染整份历史。
pub fn formatLine(rec: Record, buf: []u8) ![]const u8 {
    var b_id: [128]u8 = undefined;
    var b_proj: [256]u8 = undefined;
    var b_url: [1024]u8 = undefined;
    var b_scn: [128]u8 = undefined;
    const id = try escapeInto(&b_id, rec.job_id);
    const proj = try escapeInto(&b_proj, rec.project);
    const url = try escapeInto(&b_url, rec.target_url);
    const scn = try escapeInto(&b_scn, rec.scenario);
    return std.fmt.bufPrint(buf, "{{\"job_id\":\"{s}\",\"project\":\"{s}\",\"target_url\":\"{s}\",\"scenario\":\"{s}\",\"status\":\"{s}\",\"sla_pass\":{s},\"concurrency\":{d},\"duration_s\":{d:.3},\"qps\":{d:.2},\"p50_ms\":{d:.3},\"p90_ms\":{d:.3},\"p99_ms\":{d:.3},\"errors\":{d},\"total_requests\":{d},\"elapsed_s\":{d:.3},\"created_at_s\":{d}}}\n", .{
        id,
        proj,
        url,
        scn,
        rec.status.asString(),
        if (rec.sla_pass) "true" else "false",
        rec.concurrency,
        rec.duration_s,
        rec.qps,
        rec.p50_ms,
        rec.p90_ms,
        rec.p99_ms,
        rec.errors,
        rec.total_requests,
        rec.elapsed_s,
        rec.created_at_s,
    });
}

/// 追加一行，返回追加后的文件字节数（失败 → null）。
/// best-effort：任何失败打 WARN，不影响调用方，更不能打断正在跑的压测。
pub fn appendLine(path: []const u8, line: []const u8) ?u64 {
    const p_z = std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}", .{path}, 0) catch {
        std.debug.print("WARN: job store: 路径分配失败，历史未落盘\n", .{});
        return null;
    };
    defer std.heap.page_allocator.free(p_z);
    const fd = c.open(p_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_APPEND, @as(c_uint, 0o644));
    if (fd < 0) {
        std.debug.print("WARN: job store: 打开 {s} 失败，历史未落盘\n", .{path});
        return null;
    }
    var written: usize = 0;
    while (written < line.len) {
        const n = c.write(fd, line.ptr + written, line.len - written);
        if (n <= 0) {
            std.debug.print("WARN: job store: 写 {s} 失败（{d}/{d} 字节）\n", .{ path, written, line.len });
            break;
        }
        written += @intCast(n);
    }
    // O_APPEND 下 lseek(0,SEEK_END) 就是写完之后的文件大小，省掉一次 stat
    const sz = c.lseek(fd, 0, c.SEEK_END);
    _ = c.close(fd);
    if (sz < 0) return null;
    return @intCast(sz);
}

/// 记录落盘 + 越界压缩。
pub fn append(path: []const u8, rec: Record) void {
    var buf: [4096]u8 = undefined;
    const line = formatLine(rec, &buf) catch {
        std.debug.print("WARN: job store: 记录序列化失败（字段过长），任务 {s} 未落盘\n", .{rec.job_id});
        return;
    };
    if (appendLine(path, line)) |sz| {
        if (sz > ROTATE_BYTES) compactToTail(path, KEEP_LINES);
    }
}

/// 只保留最后 keep 行（读尾部→整体重写），供长跑 cron 环境控制文件体积。
pub fn compactToTail(path: []const u8, keep: usize) void {
    const alloc = std.heap.page_allocator;
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(alloc);
    readFile(alloc, path, &text) catch return;

    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, text.items, '\n');
    while (it.next()) |ln| {
        if (std.mem.trim(u8, ln, " \t\r").len == 0) continue;
        lines.append(alloc, ln) catch return;
    }
    const start = if (lines.items.len > keep) lines.items.len - keep else 0;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    for (lines.items[start..]) |ln| {
        out.appendSlice(alloc, ln) catch return;
        out.append(alloc, '\n') catch return;
    }

    const p_z = std.fmt.allocPrintSentinel(alloc, "{s}", .{path}, 0) catch return;
    defer alloc.free(p_z);
    const fd = c.open(p_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o644));
    if (fd < 0) return;
    defer _ = c.close(fd);
    var written: usize = 0;
    while (written < out.items.len) {
        const n = c.write(fd, out.items.ptr + written, out.items.len - written);
        if (n <= 0) break;
        written += @intCast(n);
    }
}

fn readFile(allocator: std.mem.Allocator, path: []const u8, out: *std.ArrayListUnmanaged(u8)) !void {
    const p_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{path}, 0);
    defer allocator.free(p_z);
    const fd = c.open(p_z.ptr, c.O_RDONLY, @as(c_uint, 0o644));
    if (fd < 0) return error.NotFound;
    defer _ = c.close(fd);
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = c.read(fd, &chunk, chunk.len);
        if (n == 0) break;
        if (n < 0) return error.ReadFailed;
        try out.appendSlice(allocator, chunk[0..@intCast(n)]);
    }
}

/// 释放记录的字符串所有权并复位。挤出新记录前必须先调它，
/// 否则读一份很长的历史就是按行泄漏（ui 常驻进程会一直挂着）。
pub fn freeRecord(allocator: std.mem.Allocator, rec: *Record) void {
    if (rec.job_id.len > 0) allocator.free(@constCast(rec.job_id));
    if (rec.project.len > 0) allocator.free(@constCast(rec.project));
    if (rec.target_url.len > 0) allocator.free(@constCast(rec.target_url));
    if (rec.scenario.len > 0) allocator.free(@constCast(rec.scenario));
    rec.* = .{};
}

/// 读尾部最多 max 条记录，按旧→新返回。坏行跳过（一行损坏不该让整份历史不可用）。
pub fn loadTail(allocator: std.mem.Allocator, path: []const u8, max: usize) ![]Record {
    var out: std.ArrayListUnmanaged(Record) = .empty;
    if (max == 0) return out.toOwnedSlice(allocator);

    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(allocator);
    try readFile(allocator, path, &text);

    const cap = @min(max, MAX_RESTORE);
    var ring: [MAX_RESTORE]Record = std.mem.zeroes([MAX_RESTORE]Record);
    var ring_n: usize = 0;
    var it = std.mem.splitScalar(u8, text.items, '\n');
    while (it.next()) |ln| {
        const trimmed = std.mem.trim(u8, ln, " \t\r");
        if (trimmed.len == 0) continue;
        const parsed = std.json.parseFromSlice(Record, allocator, trimmed, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        if (parsed.value.job_id.len == 0) continue;
        var rec = parsed.value;
        // parsed.deinit() 会释放这些字符串，因此必须各自 dupe 出来
        rec.job_id = allocator.dupe(u8, parsed.value.job_id) catch continue;
        rec.project = allocator.dupe(u8, parsed.value.project) catch continue;
        rec.target_url = allocator.dupe(u8, parsed.value.target_url) catch continue;
        rec.scenario = allocator.dupe(u8, parsed.value.scenario) catch continue;

        const idx = ring_n % cap;
        if (ring_n >= cap) freeRecord(allocator, &ring[idx]); // 被挤出去的旧记录要先释放
        ring[idx] = rec;
        ring_n += 1;
    }

    const n = @min(ring_n, cap);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        // 环里最后写入的不一定是最新：按写入序号还原旧→新顺序
        const src = (ring_n - n + i) % cap;
        try out.append(allocator, ring[src]);
    }
    return out.toOwnedSlice(allocator);
}

/// 从 job_id（"job-1001"）取序号，供重启后 next_id 续接，避免 id 撞车。
pub fn seqOf(job_id: []const u8) ?u64 {
    const dash = std.mem.lastIndexOfScalar(u8, job_id, '-') orelse return null;
    return std.fmt.parseInt(u64, job_id[dash + 1 ..], 10) catch null;
}

/// 纯函数版路径解析（便于单测）：env 有值且装得下就用它，否则用默认名。
pub fn resolveStorePath(env_value: ?[]const u8, buf: []u8) []const u8 {
    const want = if (env_value) |v| (if (v.len > 0) v else DEFAULT_PATH) else DEFAULT_PATH;
    if (want.len > buf.len) return DEFAULT_PATH; // 缓冲装不下：退回静态默认名（切片依旧有效）
    @memcpy(buf[0..want.len], want);
    return buf[0..want.len];
}

/// 存储路径：ZLBENCH_JOB_STORE 优先，否则 cwd 下 zlbench_jobs.jsonl。
pub fn pathFromEnv(buf: []u8) []const u8 {
    var env_val: ?[]const u8 = null;
    if (c.getenv("ZLBENCH_JOB_STORE")) |ptr| {
        env_val = std.mem.span(ptr);
    }
    return resolveStorePath(env_val, buf);
}

test "job_store: formatLine escapes quotes and backslashes and round-trips" {
    const allocator = std.testing.allocator;
    var buf: [4096]u8 = undefined;
    const rec = Record{
        .job_id = "job-1001",
        .project = "p\"1",
        .target_url = "http://10.0.0.1:8080/a\\b",
        .scenario = "blast",
        .status = .COMPLETED,
        .sla_pass = true,
        .concurrency = 1000,
        .qps = 1234.5,
        .p99_ms = 9.876,
        .created_at_s = 1700000000,
    };
    const line = try formatLine(rec, &buf);
    try std.testing.expect(std.mem.endsWith(u8, line, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, line, "\"project\":\"p\\\"1\"") != null);

    const parsed = try std.json.parseFromSlice(Record, allocator, std.mem.trimEnd(u8, line, "\n"), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("job-1001", parsed.value.job_id);
    try std.testing.expectEqualStrings("p\"1", parsed.value.project);
    try std.testing.expectEqualStrings("http://10.0.0.1:8080/a\\b", parsed.value.target_url);
    try std.testing.expectEqual(Status.COMPLETED, parsed.value.status);
    try std.testing.expect(parsed.value.sla_pass);
    try std.testing.expectEqual(@as(f64, 1234.5), parsed.value.qps);
    try std.testing.expectEqual(@as(i64, 1700000000), parsed.value.created_at_s);
}

test "job_store: formatLine refuses instead of emitting a half line" {
    var buf: [32]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, formatLine(.{ .job_id = "job-100000", .target_url = "http://example.com/very/long/path" }, &buf));
}

test "job_store: escapeInto handles control bytes and overflow" {
    var d: [32]u8 = undefined;
    const got = try escapeInto(&d, "a\tb\x01c");
    try std.testing.expectEqualStrings("a\\tb\\u0001c", got);
    var tiny: [4]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, escapeInto(&tiny, "a\"b\"c"));
}

fn tmpStorePath(buf: []u8, tag: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "/tmp/zlbench-jobs-{s}-{d}.jsonl", .{ tag, time.nanoTimestamp() }) catch unreachable; // unreachable-proof: buf is sized for the /tmp path
}

fn unlinkPath(path: []const u8) void {
    const p_z = std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}", .{path}, 0) catch return;
    defer std.heap.page_allocator.free(p_z);
    _ = c.unlink(p_z.ptr);
}

pub fn freeRecords(allocator: std.mem.Allocator, recs: []Record) void {
    for (recs) |*r| freeRecord(allocator, r);
    allocator.free(recs);
}

test "job_store: append then loadTail returns newest records in order" {
    const allocator = std.testing.allocator;
    var pb: [128]u8 = undefined;
    const path = tmpStorePath(&pb, "tail");
    defer unlinkPath(path);

    var i: usize = 0;
    while (i < 3) : (i += 1) {
        var id_buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "job-{d}", .{1001 + i});
        append(path, .{ .job_id = id, .project = "proj", .target_url = "http://h/", .scenario = "blast", .qps = @as(f64, @floatFromInt(i)) });
    }
    const recs = try loadTail(allocator, path, MAX_RESTORE);
    defer freeRecords(allocator, recs);
    try std.testing.expectEqual(@as(usize, 3), recs.len);
    try std.testing.expectEqualStrings("job-1001", recs[0].job_id);
    try std.testing.expectEqualStrings("job-1003", recs[2].job_id);

    // 上限生效：只回尾部 2 条，顺序仍是旧→新
    const two = try loadTail(allocator, path, 2);
    defer freeRecords(allocator, two);
    try std.testing.expectEqual(@as(usize, 2), two.len);
    try std.testing.expectEqualStrings("job-1002", two[0].job_id);
    try std.testing.expectEqualStrings("job-1003", two[1].job_id);

    // 空 max 返回空集合，不能除零
    const none = try loadTail(allocator, path, 0);
    defer allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "job_store: loadTail skips corrupt lines and reports missing file" {
    const allocator = std.testing.allocator;
    var pb: [128]u8 = undefined;
    const path = tmpStorePath(&pb, "bad");
    defer unlinkPath(path);

    append(path, .{ .job_id = "job-2001", .target_url = "http://a/" });
    _ = appendLine(path, "this-is-not-json\n");
    append(path, .{ .job_id = "job-2002", .target_url = "http://b/" });

    const recs = try loadTail(allocator, path, MAX_RESTORE);
    defer freeRecords(allocator, recs);
    try std.testing.expectEqual(@as(usize, 2), recs.len);
    try std.testing.expectEqualStrings("job-2001", recs[0].job_id);
    try std.testing.expectEqualStrings("job-2002", recs[1].job_id);

    try std.testing.expectError(error.NotFound, loadTail(allocator, "/tmp/zlbench-jobs-definitely-missing.jsonl", 8));
}

test "job_store: compactToTail keeps the newest lines only" {
    const allocator = std.testing.allocator;
    var pb: [128]u8 = undefined;
    const path = tmpStorePath(&pb, "compact");
    defer unlinkPath(path);

    var i: usize = 0;
    while (i < 10) : (i += 1) {
        var id_buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "job-{d}", .{3000 + i});
        append(path, .{ .job_id = id, .target_url = "http://h/" });
    }
    compactToTail(path, 4);
    const recs = try loadTail(allocator, path, MAX_RESTORE);
    defer freeRecords(allocator, recs);
    try std.testing.expectEqual(@as(usize, 4), recs.len);
    try std.testing.expectEqualStrings("job-3006", recs[0].job_id);
    try std.testing.expectEqualStrings("job-3009", recs[3].job_id);
}

test "job_store: seqOf and resolveStorePath stay honest on junk input" {
    try std.testing.expectEqual(@as(?u64, 1001), seqOf("job-1001"));
    try std.testing.expectEqual(@as(?u64, null), seqOf("job-abc"));
    try std.testing.expectEqual(@as(?u64, null), seqOf(""));

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(DEFAULT_PATH, resolveStorePath(null, &buf));
    // 默认名也必须回填进调用方缓冲：webui 侧是按返回长度去切自己的 buf 用的，
    // 不回填就会拿未初始化内存当路径（跑不到落盘才暴露，所以这里直接断言内容）。
    try std.testing.expectEqualStrings(DEFAULT_PATH, buf[0..DEFAULT_PATH.len]);
    try std.testing.expectEqualStrings(DEFAULT_PATH, resolveStorePath("", &buf));
    try std.testing.expectEqualStrings("/var/lib/zlbench/jobs.jsonl", resolveStorePath("/var/lib/zlbench/jobs.jsonl", &buf));
    // 装不下的路径宁可用默认，也不能写坏半截路径
    var tiny: [4]u8 = undefined;
    try std.testing.expectEqualStrings(DEFAULT_PATH, resolveStorePath("/way/too/long/for/the/buffer.jsonl", &tiny));
}
