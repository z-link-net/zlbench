//! 时序采样落盘与回读，用于曲线与拐点定位。
const std = @import("std");
const time = @import("../stats/time.zig");
const swallowed = @import("../swallowed.zig");
const metrics = @import("../stats/metrics.zig");

const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
});

/// 一条时序采样行：按固定间隔（默认 1s）产出，用于画曲线和事后定位拐点。
///
/// 与整轮聚合报告的分工：报告回答"这一轮怎么样"，时序回答"这一轮中间发生了什么"
/// —— 例如第 30 秒开始 p99 从 2ms 跳到 40ms、RSS 开始线性增长、
/// 或请求数突然掉零（客户端饱和/服务端限流）。
pub const Row = struct {
    /// 相对测量起点的累计秒数
    t_s: f64 = 0,
    /// 本行覆盖的窗口长度（秒）
    interval_s: f64 = 0,
    window_start_ns: u64 = 0,
    window_end_ns: u64 = 0,
    qps: f64 = 0,
    requests: u64 = 0,
    errors: u64 = 0,
    outcomes: metrics.RequestOutcomes = .{},
    bytes: u64 = 0,
    /// 本区间内的延迟分位（0 = 本次运行未采集区间分位）
    p50_ns: u64 = 0,
    p99_ns: u64 = 0,
    /// 发压侧自身资源占用（0 = 不可用）
    rss_kb: u64 = 0,
    fds: u64 = 0,
    cpu_pct: f64 = 0,
    /// 分布式客户端逐秒时序的节点归属；单机为 null（JSONL 行格式不变）。
    node: ?[]const u8 = null,
    node_index: usize = 0,
    /// ladder/adaptive 多步场景的步号/重复号；单步场景为 null。
    step: ?usize = null,
    repeat: ?usize = null,
};

const quoteJsonField = @import("../stats/metrics_aggregate.zig").quoteJsonField;

pub const Format = enum { csv, jsonl };
const max_sparse_bytes = metrics.LatencyHistogram.BUCKET_COUNT * 26;
pub const max_histogram_row_bytes = max_sparse_bytes + 1024;
pub const SampleLoss = enum { budget_exceeded, retention_expired, spool_unavailable };
pub const budget_marker = "{\"sample_loss\":\"budget_exceeded\"}\n";
pub const telemetry_prefix = "ZLBENCH_LIVE_V1 ";

/// 按扩展名选格式：`.jsonl` / `.ndjson` 走 JSONL，其余一律 CSV。
/// JSONL 的优势是后续可以直接追加元数据行（CSV 表头位移会破坏下游解析）。
pub fn formatForPath(path: []const u8) Format {
    if (std.mem.endsWith(u8, path, ".jsonl") or std.mem.endsWith(u8, path, ".ndjson")) return .jsonl;
    return .csv;
}

pub fn headerLine(format: Format) []const u8 {
    return switch (format) {
        .csv => "t_s,interval_s,qps,requests,errors,bytes,p50_ms,p99_ms,rss_kb,fds,cpu_pct,success,non_2xx,failed,success_qps,error_qps\n",
        .jsonl => "",
    };
}

/// 单行序列化（纯函数，便于单测）。缓冲不足时截断并用空行表示失败，
/// 调用方因此永远不会写出半行 CSV 破坏下游解析。
pub fn formatRow(row: Row, format: Format, buf: []u8) []const u8 {
    if (format == .jsonl and (row.node != null or row.step != null or row.repeat != null)) {
        var base_buf: [512]u8 = undefined;
        var base_row = row;
        base_row.node = null;
        base_row.step = null;
        base_row.repeat = null;
        const base = formatRowBase(base_row, .jsonl, &base_buf);
        if (base.len < 2 or base[base.len - 1] != '\n' or base[base.len - 2] != '}') return "";
        var extra_buf: [192]u8 = undefined;
        var extra_len: usize = 0;
        if (row.node) |node| {
            var quoted_buf: [256]u8 = undefined;
            const quoted = quoteJsonField(&quoted_buf, node) orelse return "";
            const piece = std.fmt.bufPrint(extra_buf[extra_len..], ",\"node\":{s},\"node_index\":{d}", .{
                quoted, row.node_index,
            }) catch return "";
            extra_len += piece.len;
        }
        if (row.step) |step| {
            const piece = std.fmt.bufPrint(extra_buf[extra_len..], ",\"step\":{d}", .{step}) catch return "";
            extra_len += piece.len;
        }
        if (row.repeat) |repeat| {
            const piece = std.fmt.bufPrint(extra_buf[extra_len..], ",\"repeat\":{d}", .{repeat}) catch return "";
            extra_len += piece.len;
        }
        const head = std.fmt.bufPrint(buf, "{s}{s}}}", .{ base[0 .. base.len - 2], extra_buf[0..extra_len] }) catch return "";
        if (buf.len - head.len < 1) return "";
        buf[head.len] = '\n';
        return buf[0 .. head.len + 1];
    }
    return formatRowBase(row, format, buf);
}

fn formatRowBase(row: Row, format: Format, buf: []u8) []const u8 {
    const p50_ms = @as(f64, @floatFromInt(row.p50_ns)) / 1_000_000.0;
    const p99_ms = @as(f64, @floatFromInt(row.p99_ns)) / 1_000_000.0;
    const success_qps: f64 = if (row.interval_s > 0)
        @as(f64, @floatFromInt(row.outcomes.success)) / row.interval_s
    else
        0;
    const error_qps: f64 = if (row.interval_s > 0)
        @as(f64, @floatFromInt(row.outcomes.non_2xx +| row.outcomes.failed)) / row.interval_s
    else
        0;
    return switch (format) {
        .csv => std.fmt.bufPrint(buf, "{d:.2},{d:.2},{d:.1},{d},{d},{d},{d:.3},{d:.3},{d},{d},{d:.1},{d},{d},{d},{d:.1},{d:.1}\n", .{
            row.t_s,              row.interval_s,      row.qps,     row.requests, row.errors,  row.bytes,
            p50_ms,               p99_ms,              row.rss_kb,  row.fds,      row.cpu_pct, row.outcomes.success,
            row.outcomes.non_2xx, row.outcomes.failed, success_qps, error_qps,
        }) catch "",
        .jsonl => std.fmt.bufPrint(buf, "{{\"t_s\":{d:.2},\"interval_s\":{d:.2},\"qps\":{d:.1},\"requests\":{d},\"errors\":{d},\"bytes\":{d},\"p50_ms\":{d:.3},\"p99_ms\":{d:.3},\"rss_kb\":{d},\"fds\":{d},\"cpu_pct\":{d:.1},\"success_qps\":{d:.1},\"error_qps\":{d:.1},\"window_start_ns\":{d},\"window_end_ns\":{d},\"outcomes\":{{\"success\":{d},\"non_2xx\":{d},\"failed\":{d}}}}}\n", .{
            row.t_s,   row.interval_s,      row.qps,           row.requests,         row.errors,           row.bytes,
            p50_ms,    p99_ms,              row.rss_kb,        row.fds,              row.cpu_pct,          success_qps,
            error_qps, row.window_start_ns, row.window_end_ns, row.outcomes.success, row.outcomes.non_2xx, row.outcomes.failed,
        }) catch "",
    };
}

/// 时序文件写入器。打开即写表头，每行一次 write(2)。
///
/// 写失败不 panic、不中断压测：采样是旁路观察，绝不能因为磁盘满把正在跑的
/// 压测打断；错误累计在 `write_errors` 里，由调用方在结束时报告。
pub const Sink = struct {
    fd: c_int = -1,
    format: Format = .csv,
    rows: usize = 0,
    write_errors: usize = 0,
    framed_stderr: bool = false,
    remaining_bytes: ?usize = null,
    budget_exhausted: bool = false,

    pub fn stderrTelemetry() Sink {
        return .{ .fd = c.STDERR_FILENO, .format = .jsonl, .framed_stderr = true };
    }

    pub fn openSpool(allocator: std.mem.Allocator, path: []const u8, budget: usize) !Sink {
        if (budget < budget_marker.len) return error.InvalidSampleBudget;
        const file = try std.fmt.allocPrintSentinel(allocator, "{s}", .{path}, 0);
        defer allocator.free(file);
        const fd = c.open(file.ptr, c.O_WRONLY | c.O_CLOEXEC);
        if (fd < 0) return error.FileOpenFailed;
        return .{ .fd = fd, .format = .jsonl, .remaining_bytes = budget };
    }

    pub fn open(allocator: std.mem.Allocator, path: []const u8) !Sink {
        const p_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{path}, 0);
        defer allocator.free(p_z);
        const fd = c.open(p_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o644));
        if (fd < 0) return error.FileOpenFailed;

        var sink = Sink{ .fd = fd, .format = formatForPath(path) };
        const hdr = headerLine(sink.format);
        if (hdr.len > 0 and !sink.writeRaw(hdr)) {
            sink.close();
            return error.WriteFailed;
        }
        return sink;
    }

    fn writeRaw(self: *Sink, bytes: []const u8) bool {
        if (self.remaining_bytes) |remaining| {
            if (self.budget_exhausted) return false;
            if (bytes.len > remaining - budget_marker.len) {
                self.budget_exhausted = true;
                _ = self.writeBytes(budget_marker);
                self.write_errors += 1;
                return false;
            }
            // 在尝试写入前预留完整空间，I/O 错误时亦然。
            self.remaining_bytes = remaining - bytes.len;
        }
        if (self.framed_stderr) {
            var frame: [telemetry_prefix.len + max_histogram_row_bytes]u8 = undefined;
            if (bytes.len > max_histogram_row_bytes) {
                self.write_errors += 1;
                return false;
            }
            @memcpy(frame[0..telemetry_prefix.len], telemetry_prefix);
            @memcpy(frame[telemetry_prefix.len..][0..bytes.len], bytes);
            _ = std.debug.lockStderr(&.{});
            defer std.debug.unlockStderr();
            return self.writeBytes(frame[0 .. telemetry_prefix.len + bytes.len]);
        }
        return self.writeBytes(bytes);
    }

    fn writeBytes(self: *Sink, bytes: []const u8) bool {
        if (self.fd < 0) return false;
        var written: usize = 0;
        while (written < bytes.len) {
            const n = c.write(self.fd, bytes.ptr + written, bytes.len - written);
            if (n <= 0) {
                self.write_errors += 1;
                return false;
            }
            written += @intCast(n);
        }
        return true;
    }

    pub fn emit(self: *Sink, row: Row) void {
        if (self.fd < 0) return;
        var buf: [512]u8 = undefined;
        const line = formatRow(row, self.format, &buf);
        if (line.len == 0) {
            // 缓冲不足属于编码缺陷，按写失败计一次，避免悄悄丢行
            self.write_errors += 1;
            return;
        }
        if (!self.writeRaw(line)) return;
        self.rows += 1;
    }

    pub fn emitPhase(self: *Sink, phase: []const u8) void {
        if (self.format != .jsonl) return;
        var buf: [64]u8 = undefined;
        const row = std.fmt.bufPrint(&buf, "{{\"phase\":\"{s}\"}}\n", .{phase}) catch return;
        _ = self.writeRaw(row);
    }

    pub fn emitHistogram(self: *Sink, row: Row, histogram: *const metrics.LatencyHistogram) void {
        if (self.format != .jsonl) return self.emit(row);
        if (self.fd < 0) return;
        var buf: [max_histogram_row_bytes]u8 = undefined;
        const base = formatRow(row, .jsonl, &buf);
        if (base.len < 2) {
            self.write_errors += 1;
            return;
        }
        var len = base.len - 2;
        const header = std.fmt.bufPrint(buf[len..], ",\"latency_histogram\":{{\"version\":1,\"count\":{d},\"max_ns\":{d},\"buckets\":\"", .{
            histogram.count, histogram.max_ns,
        }) catch {
            self.write_errors += 1;
            return;
        };
        len += header.len;
        const suffix = "\"}}\n";
        if (buf.len - len < max_sparse_bytes + suffix.len) {
            self.write_errors += 1;
            return;
        }
        len += histogram.writeSparseBuckets(buf[len..][0..max_sparse_bytes]).len;
        @memcpy(buf[len..][0..suffix.len], suffix);
        len += suffix.len;
        if (self.writeRaw(buf[0..len])) self.rows += 1;
    }

    pub fn close(self: *Sink) void {
        if (self.fd < 0) return;
        if (!self.framed_stderr) _ = c.close(self.fd);
        self.fd = -1;
    }
};

test "timeseries: formatForPath picks jsonl only for jsonl extensions" {
    try std.testing.expectEqual(Format.jsonl, formatForPath("run.jsonl"));
    try std.testing.expectEqual(Format.jsonl, formatForPath("run.ndjson"));
    try std.testing.expectEqual(Format.csv, formatForPath("run.csv"));
    try std.testing.expectEqual(Format.csv, formatForPath("run.tsv"));
}

test "timeseries: formatRow emits one complete csv line with milliseconds" {
    var buf: [512]u8 = undefined;
    const row = Row{
        .t_s = 2.0,
        .interval_s = 1.0,
        .qps = 1234.5,
        .requests = 1234,
        .errors = 2,
        .bytes = 65536,
        .p50_ns = 500_000,
        .p99_ns = 12_500_000,
        .rss_kb = 41000,
        .fds = 128,
        .cpu_pct = 87.5,
        .outcomes = .{ .success = 1230, .non_2xx = 1, .failed = 1 },
    };
    const csv = formatRow(row, .csv, &buf);
    try std.testing.expectEqualStrings("2.00,1.00,1234.5,1234,2,65536,0.500,12.500,41000,128,87.5,1230,1,1,1230.0,2.0\n", csv);
    try std.testing.expectEqual(@as(u8, '\n'), csv[csv.len - 1]);
}

test "timeseries: formatRow emits parseable jsonl" {
    var buf: [512]u8 = undefined;
    const line = formatRow(Row{ .t_s = 1.0, .interval_s = 1.0, .qps = 10.0, .p99_ns = 2_000_000 }, .jsonl, &buf);
    try std.testing.expect(std.mem.endsWith(u8, line, "\n"));
    const trimmed = std.mem.trimEnd(u8, line, "\n");
    try std.testing.expect(std.mem.startsWith(u8, trimmed, "{\"t_s\":1.00,"));
    try std.testing.expect(std.mem.indexOf(u8, trimmed, "\"p99_ms\":2.000") != null);
    try std.testing.expect(std.mem.indexOf(u8, trimmed, "\"success_qps\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, trimmed, "\"error_qps\":") != null);
}

test "timeseries: distributed node attribution is emitted as extra jsonl fields" {
    var buf: [512]u8 = undefined;
    const plain = formatRow(Row{ .t_s = 1.0, .interval_s = 1.0, .qps = 10.0 }, .jsonl, &buf);
    try std.testing.expect(std.mem.indexOf(u8, plain, "\"node\"") == null);
    const with_node = formatRow(Row{ .t_s = 1.0, .interval_s = 1.0, .qps = 10.0, .node = "192.168.2.31", .node_index = 2, .step = 3, .repeat = 1 }, .jsonl, &buf);
    try std.testing.expect(std.mem.indexOf(u8, with_node, "\"node\":\"192.168.2.31\",\"node_index\":2,\"step\":3,\"repeat\":1}") != null);
    try std.testing.expect(std.mem.endsWith(u8, with_node, "}\n"));
}

test "timeseries: Sink writes header then rows to a real file" {
    const allocator = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/zlbench-ts-{d}.csv", .{time.nanoTimestamp()});
    defer std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), path) catch {
        swallowed.note(.temp_cleanup);
    };

    var sink = try Sink.open(allocator, path);
    sink.emit(.{ .t_s = 1.0, .interval_s = 1.0, .qps = 10.0 });
    sink.emit(.{ .t_s = 2.0, .interval_s = 1.0, .qps = 20.0 });
    try std.testing.expectEqual(@as(usize, 2), sink.rows);
    try std.testing.expectEqual(@as(usize, 0), sink.write_errors);
    sink.close();

    const text = try std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), path, allocator, .limited(4096));
    defer allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, "t_s,interval_s"));
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, "1.00,1.00,"));
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, "2.00,1.00,"));
}
