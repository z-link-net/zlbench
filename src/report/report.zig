const std = @import("std");
pub const html = @import("html.zig");
pub const prometheus = @import("prometheus.zig");
pub const markdown = @import("markdown.zig");
pub const csv = @import("csv.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const environ = @import("../stats/environ.zig");
pub const timeseries = @import("timeseries.zig");

pub const Stability = struct {
    verdict: []const u8,
    overall_sla_pass: bool,
    evidence_incomplete: bool = false,
    cluster_first_failure: ?Breach = null,
    endpoints: []const Endpoint = &.{},

    pub const Breach = struct {
        elapsed_s: f64,
        reason: enum { interval_qps, interval_error_rate, rss_growth },
    };

    pub const Endpoint = struct {
        index: usize,
        gaps: usize = 0,
        incomplete: bool = false,
        sample_loss: ?timeseries.SampleLoss = null,
        first_failure: ?Breach = null,
    };
};

pub const ReportMetadata = struct {
    title: []const u8 = "ZLBench Performance Evaluation Report",
    target_url: []const u8 = "http://127.0.0.1:8080/",
    proto: []const u8 = "HTTP/1.1",
    timestamp: []const u8 = "",
    duration_s: f64 = 0.0,
    concurrency: usize = 0,
    workers: usize = 0,
    sla_verdict: []const u8 = "PASS",
    sla_pass: bool = true,
    stability: ?Stability = null,
    evidence_json: ?[]const u8 = null,
    /// 可复现环境元数据（P3-1）。为空时不输出该段，保持旧报表格式兼容。
    environment: ?*const environ.Environment = null,
    /// 区间时序采样（P3-2）。len < 2 时不画折线——两个点画不出趋势。
    timeline: []const timeseries.Row = &.{},
};

pub const MetricPoint = struct {
    label: []const u8,
    x: f64,
    y: f64,
};

pub const LadderStepData = struct {
    concurrency: usize,
    qps: f64,
    p50_ms: f64,
    p90_ms: f64,
    p99_ms: f64,
    errors: u64,
    error_rate_pct: f64,
    sla_pass: bool,
    // 重复采样区间统计（repeat=1 时为单点值）
    repeats: usize = 1,
    qps_min: f64 = 0,
    qps_max: f64 = 0,
    qps_stddev: f64 = 0,
    p99_worst_ms: f64 = 0,
    /// 均值 95% 置信半宽（t 分布）；repeats<2 时为 0 = 无法估计
    qps_ci95: f64 = 0,
    p99_ci95: f64 = 0,
    /// 相对上一档的显著性结论："baseline"/"improvement"/"plateau"/"regression"/"undetermined"
    trend: []const u8 = "undetermined",
};

pub const SoakSampleData = struct {
    sample_idx: usize,
    elapsed_s: f64,
    qps: f64,
    p50_ms: f64,
    p99_ms: f64,
    errors: u64,
};

pub const CapacityResultData = struct {
    scenario_name: []const u8,
    target_conns: usize,
    established_conns: usize,
    dropped_conns: usize,
    connect_rate: f64,
    p99_ms: f64,
    qps: f64,
    success: bool,
    sla_verdict: []const u8,
};

const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
});

pub const BufferWriter = struct {
    list: std.ArrayListUnmanaged(u8) = .empty,
    allocator: std.mem.Allocator,

    pub fn print(self: *BufferWriter, comptime fmt: []const u8, args: anytype) !void {
        var buf: [16384]u8 = undefined;
        if (std.fmt.bufPrint(&buf, fmt, args)) |s| {
            try self.list.appendSlice(self.allocator, s);
        } else |_| {
            const big = try std.fmt.allocPrint(self.allocator, fmt, args);
            defer self.allocator.free(big);
            try self.list.appendSlice(self.allocator, big);
        }
    }

    pub fn writeAll(self: *BufferWriter, bytes: []const u8) !void {
        try self.list.appendSlice(self.allocator, bytes);
    }

    pub fn deinit(self: *BufferWriter) void {
        self.list.deinit(self.allocator);
    }
};

pub fn saveBufferToFile(allocator: std.mem.Allocator, path: []const u8, content: []const u8) !void {
    const p_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{path}, 0);
    defer allocator.free(p_z);
    const fd = c.open(p_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o644));
    if (fd < 0) return error.FileOpenFailed;
    defer _ = c.close(fd);
    var written: usize = 0;
    while (written < content.len) {
        const n = c.write(fd, content[written..].ptr, content.len - written);
        if (n <= 0) return error.WriteFailed;
        written += @intCast(n);
    }
}

pub fn exportRunReports(
    allocator: std.mem.Allocator,
    html_path: ?[]const u8,
    prom_path: ?[]const u8,
    md_path: ?[]const u8,
    meta: ReportMetadata,
    agg: *const metrics.AggregatedMetrics,
) !void {
    try exportRunReportsFull(allocator, html_path, prom_path, md_path, null, null, meta, agg);
}

/// P2-11: 完整导出支持 CSV 和 JUnit XML 格式
pub fn exportRunReportsFull(
    allocator: std.mem.Allocator,
    html_path: ?[]const u8,
    prom_path: ?[]const u8,
    md_path: ?[]const u8,
    csv_path: ?[]const u8,
    junit_path: ?[]const u8,
    meta: ReportMetadata,
    agg: *const metrics.AggregatedMetrics,
) !void {
    if (html_path) |hp| {
        if (hp.len > 0) {
            var bw = BufferWriter{ .allocator = allocator };
            defer bw.deinit();
            try html.writeRunHtml(&bw, meta, agg);
            try saveBufferToFile(allocator, hp, bw.list.items);
            std.debug.print("  [✓] Interactive HTML report exported: {s}\n", .{hp});
        }
    }
    if (prom_path) |pp| {
        if (pp.len > 0) {
            var bw = BufferWriter{ .allocator = allocator };
            defer bw.deinit();
            try prometheus.writeRunPrometheus(&bw, meta, agg);
            try saveBufferToFile(allocator, pp, bw.list.items);
            std.debug.print("  [✓] Prometheus metrics exported:    {s}\n", .{pp});
        }
    }
    if (md_path) |mp| {
        if (mp.len > 0) {
            var bw = BufferWriter{ .allocator = allocator };
            defer bw.deinit();
            try markdown.writeRunMarkdown(&bw, meta, agg);
            try saveBufferToFile(allocator, mp, bw.list.items);
            std.debug.print("  [✓] CI Markdown summary exported:   {s}\n", .{mp});
        }
    }
    // P2-11: CSV 格式导出
    if (csv_path) |cp| {
        if (cp.len > 0) {
            var bw = BufferWriter{ .allocator = allocator };
            defer bw.deinit();
            try csv.writeRunCsv(&bw, meta, agg);
            try saveBufferToFile(allocator, cp, bw.list.items);
            std.debug.print("  [✓] CSV report exported:            {s}\n", .{cp});
        }
    }
    // P2-11: JUnit XML 格式导出（CI 集成）
    if (junit_path) |jp| {
        if (jp.len > 0) {
            var bw = BufferWriter{ .allocator = allocator };
            defer bw.deinit();
            try csv.writeRunJunitXml(&bw, meta, agg);
            try saveBufferToFile(allocator, jp, bw.list.items);
            std.debug.print("  [✓] JUnit XML report exported:      {s}\n", .{jp});
        }
    }
}

pub fn exportLadderReports(
    allocator: std.mem.Allocator,
    html_path: ?[]const u8,
    prom_path: ?[]const u8,
    md_path: ?[]const u8,
    meta: ReportMetadata,
    steps: []const LadderStepData,
) !void {
    if (html_path) |hp| {
        if (hp.len > 0) {
            var bw = BufferWriter{ .allocator = allocator };
            defer bw.deinit();
            try html.writeLadderHtml(&bw, meta, steps);
            try saveBufferToFile(allocator, hp, bw.list.items);
            std.debug.print("  [✓] Stepped Ladder HTML report:    {s}\n", .{hp});
        }
    }
    if (prom_path) |pp| {
        if (pp.len > 0) {
            var bw = BufferWriter{ .allocator = allocator };
            defer bw.deinit();
            try prometheus.writeLadderPrometheus(&bw, meta, steps);
            try saveBufferToFile(allocator, pp, bw.list.items);
            std.debug.print("  [✓] Prometheus ladder metrics:     {s}\n", .{pp});
        }
    }
    if (md_path) |mp| {
        if (mp.len > 0) {
            var bw = BufferWriter{ .allocator = allocator };
            defer bw.deinit();
            try markdown.writeLadderMarkdown(&bw, meta, steps);
            try saveBufferToFile(allocator, mp, bw.list.items);
            std.debug.print("  [✓] Ladder CI Markdown summary:    {s}\n", .{mp});
        }
    }
}

pub fn exportAdaptiveReports(
    allocator: std.mem.Allocator,
    html_path: ?[]const u8,
    prom_path: ?[]const u8,
    md_path: ?[]const u8,
    res: anytype,
) !void {
    var steps = try allocator.alloc(LadderStepData, res.samples.len);
    defer allocator.free(steps);
    for (res.samples, 0..) |s, i| {
        steps[i] = LadderStepData{
            .concurrency = s.concurrency,
            .qps = s.qps,
            .p50_ms = s.p50_ms,
            .p90_ms = s.p90_ms,
            .p99_ms = s.p99_ms,
            .errors = s.errors,
            .error_rate_pct = s.error_rate_pct,
            .sla_pass = !s.circuit_broken,
        };
    }
    const meta = ReportMetadata{
        .title = "ZLBench Autonomous Load Shaping & Knee-Point Report",
        .target_url = res.target_url,
        .proto = res.proto,
        .concurrency = res.knee_point_concurrency,
        .duration_s = @as(f64, @floatFromInt(res.total_steps)) * 2.0,
        .sla_verdict = if (res.circuit_broken) "CLIFF EXCEEDED" else "OPTIMAL KNEE-POINT FOUND",
        .sla_pass = !res.circuit_broken,
    };
    try exportLadderReports(allocator, html_path, prom_path, md_path, meta, steps);
}

pub fn exportGrafanaDashboard(allocator: std.mem.Allocator, path: []const u8) !void {
    var bw = BufferWriter{ .allocator = allocator };
    defer bw.deinit();
    try prometheus.writeGrafanaDashboard(&bw);
    try saveBufferToFile(allocator, path, bw.list.items);
    std.debug.print("  [✓] Grafana Dashboard JSON exported: {s}\n", .{path});
}

test "report: report formatting generators" {
    const allocator = std.testing.allocator;
    var agg = metrics.AggregatedMetrics{};
    agg.duration_s = 5.0;
    agg.requests_completed = 50000;
    agg.bytes_received = 1024 * 1024 * 50;
    agg.qps = 10000.0;
    agg.status_2xx = 50000;
    agg.latency.record(500_000); // 0.5ms
    agg.latency.record(1_000_000); // 1.0ms
    agg.latency.record(2_000_000); // 2.0ms

    const meta = ReportMetadata{
        .title = "Unit Test Report",
        .target_url = "http://127.0.0.1:8080/test",
        .proto = "HTTP/1.1",
        .duration_s = 5.0,
        .concurrency = 100,
        .workers = 4,
        .sla_verdict = "PASS",
        .sla_pass = true,
    };

    // Test HTML generation
    {
        var bw = BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        try html.writeRunHtml(&bw, meta, &agg);
        const out = bw.list.items;
        try std.testing.expect(out.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, out, "<!DOCTYPE html>") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "Unit Test Report") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "http://127.0.0.1:8080/test") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "<svg") != null);
    }

    // Test Markdown generation
    {
        var bw = BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        try markdown.writeRunMarkdown(&bw, meta, &agg);
        const out = bw.list.items;
        try std.testing.expect(out.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, out, "# 🚀 ZLBench Benchmark Report") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "HTTP/1.1") != null);
    }

    // Test Prometheus metrics generation
    {
        var bw = BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        try prometheus.writeRunPrometheus(&bw, meta, &agg);
        const out = bw.list.items;
        try std.testing.expect(out.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, out, "zlbench_requests_total") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "zlbench_qps") != null);
    }

    // Test Grafana Dashboard generation and JSON syntax validity
    {
        var bw = BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        try prometheus.writeGrafanaDashboard(&bw);
        const out = bw.list.items;
        try std.testing.expect(out.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, out, "\"title\": \"ZLBench Performance & SLA Monitoring Dashboard\"") != null);

        // Verify JSON parse validity
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
    }

    // Test Ladder Step reports
    {
        const steps = [_]LadderStepData{
            .{
                .concurrency = 100,
                .qps = 20000.0,
                .p50_ms = 0.5,
                .p90_ms = 1.0,
                .p99_ms = 2.0,
                .errors = 0,
                .error_rate_pct = 0.0,
                .sla_pass = true,
            },
            .{
                .concurrency = 500,
                .qps = 80000.0,
                .p50_ms = 0.8,
                .p90_ms = 1.5,
                .p99_ms = 3.5,
                .errors = 5,
                .error_rate_pct = 0.01,
                .sla_pass = true,
            },
        };

        var bw_html = BufferWriter{ .allocator = allocator };
        defer bw_html.deinit();
        try html.writeLadderHtml(&bw_html, meta, &steps);
        try std.testing.expect(std.mem.indexOf(u8, bw_html.list.items, "ZLBench Stepped Ladder Report") != null);

        var bw_md = BufferWriter{ .allocator = allocator };
        defer bw_md.deinit();
        try markdown.writeLadderMarkdown(&bw_md, meta, &steps);
        try std.testing.expect(std.mem.indexOf(u8, bw_md.list.items, "🪜 Concurrency Escalation Matrix") != null);

        var bw_prom = BufferWriter{ .allocator = allocator };
        defer bw_prom.deinit();
        try prometheus.writeLadderPrometheus(&bw_prom, meta, &steps);
        try std.testing.expect(std.mem.indexOf(u8, bw_prom.list.items, "zlbench_ladder_step_qps") != null);
    }
}
