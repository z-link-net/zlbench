const std = @import("std");
const time = @import("../stats/time.zig");
const swallowed = @import("../swallowed.zig");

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
    qps: f64 = 0,
    requests: u64 = 0,
    errors: u64 = 0,
    bytes: u64 = 0,
    /// 本区间内的延迟分位（0 = 本次运行未采集区间分位）
    p50_ns: u64 = 0,
    p99_ns: u64 = 0,
    /// 发压侧自身资源占用（0 = 不可用）
    rss_kb: u64 = 0,
    fds: u64 = 0,
    cpu_pct: f64 = 0,
};

pub const Format = enum { csv, jsonl };

/// 按扩展名选格式：`.jsonl` / `.ndjson` 走 JSONL，其余一律 CSV。
/// JSONL 的优势是后续可以直接追加元数据行（CSV 表头位移会破坏下游解析）。
pub fn formatForPath(path: []const u8) Format {
    if (std.mem.endsWith(u8, path, ".jsonl") or std.mem.endsWith(u8, path, ".ndjson")) return .jsonl;
    return .csv;
}

pub fn headerLine(format: Format) []const u8 {
    return switch (format) {
        .csv => "t_s,interval_s,qps,requests,errors,bytes,p50_ms,p99_ms,rss_kb,fds,cpu_pct\n",
        .jsonl => "",
    };
}

/// 单行序列化（纯函数，便于单测）。缓冲不足时截断并用空行表示失败，
/// 调用方因此永远不会写出半行 CSV 破坏下游解析。
pub fn formatRow(row: Row, format: Format, buf: []u8) []const u8 {
    const p50_ms = @as(f64, @floatFromInt(row.p50_ns)) / 1_000_000.0;
    const p99_ms = @as(f64, @floatFromInt(row.p99_ns)) / 1_000_000.0;
    return switch (format) {
        .csv => std.fmt.bufPrint(buf, "{d:.2},{d:.2},{d:.1},{d},{d},{d},{d:.3},{d:.3},{d},{d},{d:.1}\n", .{
            row.t_s, row.interval_s, row.qps,    row.requests, row.errors,  row.bytes,
            p50_ms,  p99_ms,         row.rss_kb, row.fds,      row.cpu_pct,
        }) catch "",
        .jsonl => std.fmt.bufPrint(buf, "{{\"t_s\":{d:.2},\"interval_s\":{d:.2},\"qps\":{d:.1},\"requests\":{d},\"errors\":{d},\"bytes\":{d},\"p50_ms\":{d:.3},\"p99_ms\":{d:.3},\"rss_kb\":{d},\"fds\":{d},\"cpu_pct\":{d:.1}}}\n", .{
            row.t_s, row.interval_s, row.qps,    row.requests, row.errors,  row.bytes,
            p50_ms,  p99_ms,         row.rss_kb, row.fds,      row.cpu_pct,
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

    pub fn close(self: *Sink) void {
        if (self.fd < 0) return;
        _ = c.close(self.fd);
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
    };
    const csv = formatRow(row, .csv, &buf);
    try std.testing.expectEqualStrings("2.00,1.00,1234.5,1234,2,65536,0.500,12.500,41000,128,87.5\n", csv);
    try std.testing.expectEqual(@as(u8, '\n'), csv[csv.len - 1]);
}

test "timeseries: formatRow emits parseable jsonl" {
    var buf: [512]u8 = undefined;
    const line = formatRow(Row{ .t_s = 1.0, .interval_s = 1.0, .qps = 10.0, .p99_ns = 2_000_000 }, .jsonl, &buf);
    try std.testing.expect(std.mem.endsWith(u8, line, "\n"));
    const trimmed = std.mem.trimEnd(u8, line, "\n");
    try std.testing.expect(std.mem.startsWith(u8, trimmed, "{\"t_s\":1.00,"));
    try std.testing.expect(std.mem.indexOf(u8, trimmed, "\"p99_ms\":2.000") != null);
}

test "timeseries: Sink writes header then rows to a real file" {
    const allocator = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/zlbench-ts-{d}.csv", .{time.nanoTimestamp()});
    defer std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), path) catch { swallowed.note(.temp_cleanup); };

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
