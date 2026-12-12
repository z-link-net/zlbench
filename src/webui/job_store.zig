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
const soak_report = @import("soak_report.zig");
const metrics = @import("../stats/metrics.zig");
const os_paths = @import("../os_paths.zig");
const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("stdlib.h");
    @cInclude("stdio.h");
    @cInclude("sys/stat.h");
    @cInclude("errno.h");
});

pub const DEFAULT_PATH = "zlbench_jobs.jsonl";
/// 与 webui 的 MAX_JOBS 对齐：恢复太多也没地方放
pub const MAX_RESTORE: usize = 32;
/// 压缩后保留的行数上限，以及触发压缩的字节上限
pub const KEEP_LINES: usize = 512;
pub const max_baselines: usize = 32;
pub const ROTATE_BYTES: u64 = 1 << 20;

pub const Status = enum {
    QUEUED,
    RUNNING,
    COMPLETED,
    FAILED,
    CANCELLED,

    pub fn asString(self: Status) []const u8 {
        return switch (self) {
            .QUEUED => "QUEUED",
            .RUNNING => "RUNNING",
            .COMPLETED => "COMPLETED",
            .FAILED => "FAILED",
            .CANCELLED => "CANCELLED",
        };
    }
};

pub const Record = struct {
    job_id: []const u8 = "",
    project: []const u8 = "",
    target_url: []const u8 = "",
    scenario: []const u8 = "",
    protocol: []const u8 = "",
    status: Status = .COMPLETED,
    sla_pass: bool = false,
    sample_valid: ?bool = null,
    validity_reason: []const u8 = "",
    concurrency: usize = 0,
    duration_s: f64 = 0,
    qps: f64 = 0,
    p50_ms: f64 = 0,
    p90_ms: f64 = 0,
    p99_ms: f64 = 0,
    mb_s: f64 = 0,
    error_rate_pct: f64 = 0,
    report: ?metrics.AggregatedMetrics = null,
    endpoint_json: ?[]const u8 = null,
    run_config_json: ?[]const u8 = null,
    soak_json: ?[]const u8 = null,
    soak_verdict: ?soak_report.Verdict = null,
    overall_sla_pass: ?bool = null,
    errors: u64 = 0,
    total_requests: u64 = 0,
    elapsed_s: f64 = 0,
    created_at_s: i64 = 0,
};

/// 缓冲不足时拒绝部分记录，避免写入半行 JSON。
pub fn formatLine(rec: Record, buf: []u8) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    std.json.Stringify.value(rec, .{}, &writer) catch return error.NoSpaceLeft;
    writer.writeByte('\n') catch return error.NoSpaceLeft;
    return writer.buffered();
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
    defer _ = c.close(fd);
    if (!writeAll(fd, line) or c.fsync(fd) != 0) {
        std.debug.print("WARN: job store: 写入或同步 {s} 失败\n", .{path});
        return null;
    }
    // O_APPEND 下 lseek(0,SEEK_END) 就是写完之后的文件大小，省掉一次 stat
    const sz = c.lseek(fd, 0, c.SEEK_END);
    if (sz < 0) return null;
    return @intCast(sz);
}

/// 记录落盘 + 越界压缩。
pub fn append(path: []const u8, rec: Record) void {
    const allocator = std.heap.page_allocator;
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(rec, .{}, &writer.writer) catch {
        std.debug.print("WARN: job store: 任务 {s} 序列化失败\n", .{rec.job_id});
        return;
    };
    writer.writer.writeByte('\n') catch {
        std.debug.print("WARN: job store: 任务 {s} 未落盘\n", .{rec.job_id});
        return;
    };
    const line = writer.written();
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
    var start = lines.items.len;
    var bytes: usize = 0;
    while (start > 0 and lines.items.len - start < keep) {
        const len = lines.items[start - 1].len + 1;
        if (bytes > 0 and bytes + len > ROTATE_BYTES / 2) break;
        start -= 1;
        bytes += len;
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(alloc);
    for (lines.items[start..]) |ln| {
        out.appendSlice(alloc, ln) catch return;
        out.append(alloc, '\n') catch return;
    }

    _ = replaceFile(alloc, path, out.items, writeAll);
}

fn replaceFile(allocator: std.mem.Allocator, path: []const u8, content: []const u8, comptime write: fn (c_int, []const u8) bool) bool {
    const dest = allocator.dupeZ(u8, path) catch return false;
    defer allocator.free(dest);
    const parent = allocator.dupeZ(u8, std.fs.path.dirname(path) orelse ".") catch return false;
    defer allocator.free(parent);
    const dir = c.open(parent.ptr, c.O_RDONLY | c.O_DIRECTORY | c.O_CLOEXEC);
    if (dir < 0) return false;
    defer _ = c.close(dir);
    const temporary = std.fmt.allocPrintSentinel(allocator, "{s}.rotate.XXXXXX", .{path}, 0) catch return false;
    defer allocator.free(temporary);
    const fd = c.mkstemp(temporary.ptr);
    if (fd < 0) return false;
    defer _ = c.unlink(temporary.ptr);
    var info: c.struct_stat = undefined;
    const has_mode = c.stat(dest.ptr, &info) == 0;
    const prepared = (if (has_mode) c.fchmod(fd, info.st_mode & 0o777) == 0 else std.c._errno().* == c.ENOENT) and
        write(fd, content) and c.fsync(fd) == 0;
    const closed = c.close(fd);
    if (!prepared or closed != 0 or c.rename(temporary.ptr, dest.ptr) != 0) return false;
    if (c.fsync(dir) != 0) std.debug.print("WARN: job store: 无法同步历史目录 {s}\n", .{parent});
    return true;
}

fn writeAll(fd: c_int, content: []const u8) bool {
    var written: usize = 0;
    while (written < content.len) {
        const n = c.write(fd, content.ptr + written, content.len - written);
        if (n < 0 and std.c._errno().* == c.EINTR) continue;
        if (n <= 0) return false;
        written += @intCast(n);
    }
    return true;
}

fn readFile(allocator: std.mem.Allocator, path: []const u8, out: *std.ArrayListUnmanaged(u8)) !void {
    const p_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{path}, 0);
    defer allocator.free(p_z);
    const fd = c.open(p_z.ptr, c.O_RDONLY, @as(c_uint, 0o644));
    if (fd < 0) return if (std.c._errno().* == c.ENOENT) error.NotFound else error.ReadFailed;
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
    inline for (.{ "job_id", "project", "target_url", "scenario", "protocol", "validity_reason" }) |field| {
        const str = @field(rec, field);
        if (str.len > 0) allocator.free(str);
    }
    inline for (.{ "endpoint_json", "run_config_json", "soak_json" }) |field| {
        if (@field(rec, field)) |detail| allocator.free(detail);
    }
    rec.* = .{};
}

pub fn copyRecord(allocator: std.mem.Allocator, source: Record) !Record {
    const strings = .{ "job_id", "project", "target_url", "scenario", "protocol", "validity_reason" };
    var rec = source;
    if (rec.report) |*report| {
        report.per_node = null;
        report.worker_cpu_ids = null;
        report.validity_reason = "restored";
        report.client_saturation = if (std.mem.eql(u8, report.client_saturation, "critical"))
            "critical"
        else if (std.mem.eql(u8, report.client_saturation, "warning"))
            "warning"
        else
            "none";
    }
    inline for (strings) |field| @field(rec, field) = "";
    const details = .{ "endpoint_json", "run_config_json", "soak_json" };
    inline for (details) |field| @field(rec, field) = null;
    errdefer freeRecord(allocator, &rec);
    inline for (strings) |field| {
        const value = @field(source, field);
        if (value.len > 0) @field(rec, field) = try allocator.dupe(u8, value);
    }
    inline for (details) |field| {
        if (@field(source, field)) |detail| @field(rec, field) = try allocator.dupe(u8, detail);
    }
    return rec;
}

/// 读尾部最多 max 个任务，每个任务保留最后一条有效记录。
pub fn loadTail(allocator: std.mem.Allocator, path: []const u8, max: usize) ![]Record {
    var out: std.ArrayListUnmanaged(Record) = .empty;
    if (max == 0) return out.toOwnedSlice(allocator);

    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(allocator);
    try readFile(allocator, path, &text);

    const cap = @min(max, MAX_RESTORE);
    var ring: [MAX_RESTORE]Record = std.mem.zeroes([MAX_RESTORE]Record);
    var ring_n: usize = 0;
    errdefer for (ring[0..@min(ring_n, cap)]) |*record| freeRecord(allocator, record);
    try out.ensureTotalCapacity(allocator, cap);
    errdefer out.deinit(allocator);
    var it = std.mem.splitScalar(u8, text.items, '\n');
    while (it.next()) |ln| {
        const trimmed = std.mem.trim(u8, ln, " \t\r");
        if (trimmed.len == 0) continue;
        const parsed = std.json.parseFromSlice(Record, allocator, trimmed, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        if (parsed.value.job_id.len == 0) continue;
        const rec = try copyRecord(allocator, parsed.value);

        for (ring[0..@min(ring_n, cap)]) |*previous| {
            if (!std.mem.eql(u8, previous.job_id, rec.job_id)) continue;
            freeRecord(allocator, previous);
            previous.* = rec;
            break;
        } else {
            const idx = ring_n % cap;
            if (ring_n >= cap) freeRecord(allocator, &ring[idx]);
            ring[idx] = rec;
            ring_n += 1;
        }
    }

    const n = @min(ring_n, cap);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        // 环里最后写入的不一定是最新：按写入序号还原旧→新顺序
        const src = (ring_n - n + i) % cap;
        out.appendAssumeCapacity(ring[src]);
    }
    return out.toOwnedSlice(allocator);
}

pub fn loadBaselines(allocator: std.mem.Allocator, path: []const u8) ![]Record {
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(allocator);
    readFile(allocator, path, &text) catch |err| switch (err) {
        error.NotFound => return allocator.alloc(Record, 0),
        else => return err,
    };
    const parsed = try std.json.parseFromSlice([]const Record, allocator, text.items, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    if (parsed.value.len > max_baselines) return error.BaselineLimit;
    var records: std.ArrayListUnmanaged(Record) = .empty;
    errdefer {
        for (records.items) |*record| freeRecord(allocator, record);
        records.deinit(allocator);
    }
    try records.ensureTotalCapacity(allocator, parsed.value.len);
    for (parsed.value) |record| records.appendAssumeCapacity(try copyRecord(allocator, record));
    return records.toOwnedSlice(allocator);
}

pub fn writeBaselines(allocator: std.mem.Allocator, path: []const u8, records: []const Record) !void {
    const json = try std.json.Stringify.valueAlloc(allocator, records, .{});
    defer allocator.free(json);
    if (!replaceFile(allocator, path, json, writeAll)) return error.BaselineWriteFailed;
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

test "job_store: formatLine preserves control bytes in endpoint data" {
    const allocator = std.testing.allocator;
    const detail = "a\tb\x01c";
    var buf: [4096]u8 = undefined;
    const line = try formatLine(.{ .endpoint_json = detail }, &buf);
    const parsed = try std.json.parseFromSlice(Record, allocator, line, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(detail, parsed.value.endpoint_json.?);
}

fn tmpStorePath(buf: []u8, tag: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, os_paths.tmp_jobs_fmt, .{ tag, time.nanoTimestamp() }) catch unreachable; // unreachable-proof: buf is sized for the /tmp path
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

test "job_store: a partial rotation write leaves the original history readable" {
    const allocator = std.testing.allocator;
    const Fault = struct {
        fn writePartial(fd: c_int, data: []const u8) bool {
            _ = writeAll(fd, data[0..1]);
            return false;
        }
    };
    var pb: [128]u8 = undefined;
    const path = tmpStorePath(&pb, "partial-rotate");
    defer unlinkPath(path);
    append(path, .{ .job_id = "job-4010" });
    _ = replaceFile(allocator, path, "{\"job_id\":\"job-4011\"}\n", Fault.writePartial);
    const records = try loadTail(allocator, path, MAX_RESTORE);
    defer freeRecords(allocator, records);
    try std.testing.expectEqual(@as(usize, 1), records.len);
    try std.testing.expectEqualStrings("job-4010", records[0].job_id);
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

test "job_store: restore cap counts jobs rather than lifecycle records" {
    const allocator = std.testing.allocator;
    var pb: [128]u8 = undefined;
    const path = tmpStorePath(&pb, "distinct");
    defer unlinkPath(path);

    for (0..40) |i| {
        var id_buf: [24]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "job-{d}", .{1001 + i});
        append(path, .{ .job_id = id, .status = .RUNNING });
        append(path, .{ .job_id = id, .status = .COMPLETED, .qps = @floatFromInt(i) });
    }
    const recovered = try loadTail(allocator, path, MAX_RESTORE);
    defer freeRecords(allocator, recovered);
    try std.testing.expectEqual(MAX_RESTORE, recovered.len);
    try std.testing.expectEqualStrings("job-1009", recovered[0].job_id);
    try std.testing.expectEqualStrings("job-1040", recovered[MAX_RESTORE - 1].job_id);
    for (recovered) |record| try std.testing.expectEqual(Status.COMPLETED, record.status);
}
