const std = @import("std");
const report_mod = @import("report.zig");
const metrics_mod = @import("../stats/metrics.zig");

/// Prometheus 文本格式标签值转义：反斜杠/双引号/换行必须转义，否则破坏 exposition 解析。
/// buf 不足返回错误（fail-closed，绝不写出非法标签）。
fn promEsc(buf: []u8, s: []const u8) ![]const u8 {
    var i: usize = 0;
    for (s) |ch| {
        var piece: ?[]const u8 = null;
        switch (ch) {
            '\\' => piece = "\\\\",
            '"' => piece = "\\\"",
            '\n' => piece = "\\n",
            '\r' => piece = "\\r",
            else => {},
        }
        if (piece) |e| {
            if (i + e.len > buf.len) return error.LabelTooLong;
            @memcpy(buf[i..][0..e.len], e);
            i += e.len;
        } else {
            if (i + 1 > buf.len) return error.LabelTooLong;
            buf[i] = ch;
            i += 1;
        }
    }
    return buf[0..i];
}

/// Prometheus 原生直方图的固定边界（毫秒标签 + 纳秒值）。
/// summary 的 quantile 不能跨实例聚合，histogram_quantile() 才可以；
/// 边界按实测分布选取：loopback 亚毫秒段密集，长尾留到 10s。
const HIST_BUCKETS = [_]struct { label: []const u8, le_ns: u64 }{
    .{ .label = "0.0005", .le_ns = 500_000 }, // 0.5ms
    .{ .label = "0.001", .le_ns = 1_000_000 },
    .{ .label = "0.002", .le_ns = 2_000_000 },
    .{ .label = "0.005", .le_ns = 5_000_000 },
    .{ .label = "0.01", .le_ns = 10_000_000 },
    .{ .label = "0.025", .le_ns = 25_000_000 },
    .{ .label = "0.05", .le_ns = 50_000_000 },
    .{ .label = "0.1", .le_ns = 100_000_000 },
    .{ .label = "0.25", .le_ns = 250_000_000 },
    .{ .label = "0.5", .le_ns = 500_000_000 },
    .{ .label = "1", .le_ns = 1_000_000_000 },
    .{ .label = "2.5", .le_ns = 2_500_000_000 },
    .{ .label = "5", .le_ns = 5_000_000_000 },
    .{ .label = "10", .le_ns = 10_000_000_000 },
};

/// 累计计数：延迟 <= le_ns 的观测数。
/// le 恰好落在桶边界时该桶全部 > le，必须排除（否则每个边界多算一个桶宽）。
fn cumulativeAtOrBelow(lat: *const metrics_mod.LatencyHistogram, le_ns: u64) u64 {
    if (le_ns == 0) return 0;
    const idx = lat.bucketIndex(le_ns);
    const last = if (idx > 0 and lat.bucketIndex(le_ns - 1) != idx) idx - 1 else idx;
    var acc: u64 = 0;
    for (0..last + 1) |i| acc += lat.buckets[i];
    return acc;
}

pub fn writeRunPrometheus(writer: anytype, meta: report_mod.ReportMetadata, agg: *const metrics_mod.AggregatedMetrics) !void {
    // P3-1: 先写身份指标——没有 git sha / 内核 / sysctl 的 QPS 数字无法跨时间比较
    if (meta.environment) |env| try env.writePrometheus(writer);

    const min_s = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.min_ns)) / 1_000_000_000.0 else 0.0;
    const p50_s = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000_000.0 else 0.0;
    const p90_s = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(90.0))) / 1_000_000_000.0 else 0.0;
    const p99_s = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000_000.0 else 0.0;
    const p999_s = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(99.9))) / 1_000_000_000.0 else 0.0;
    const max_s = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.max_ns)) / 1_000_000_000.0 else 0.0;
    const sum_s = @as(f64, @floatFromInt(agg.latency.sum_ns)) / 1_000_000_000.0;

    var tbuf: [8192]u8 = undefined;
    var pbuf: [64]u8 = undefined;
    const t = try promEsc(&tbuf, meta.target_url);
    const p = try promEsc(&pbuf, meta.proto);

    // 1. Throughput & Concurrency
    try writer.print(
        \\# HELP zlbench_qps Achieved queries per second
        \\# TYPE zlbench_qps gauge
        \\zlbench_qps{{target="{s}",proto="{s}"}} {d:.2}
        \\
        \\# HELP zlbench_throughput_bytes_per_second Bandwidth throughput in bytes per second
        \\# TYPE zlbench_throughput_bytes_per_second gauge
        \\zlbench_throughput_bytes_per_second{{target="{s}",proto="{s}"}} {d:.0}
        \\
        \\# HELP zlbench_concurrency_active Active benchmark connections
        \\# TYPE zlbench_concurrency_active gauge
        \\zlbench_concurrency_active{{target="{s}",proto="{s}"}} {d}
        \\
    , .{
        t, p, agg.qps,
        t, p, agg.throughput_mb_s * 1024.0 * 1024.0,
        t, p, agg.concurrency,
    });

    // 2. Request & Error Counters
    try writer.print(
        \\# HELP zlbench_requests_total Total number of HTTP requests processed
        \\# TYPE zlbench_requests_total counter
        \\zlbench_requests_total{{target="{s}",proto="{s}",code="2xx"}} {d}
        \\zlbench_requests_total{{target="{s}",proto="{s}",code="3xx"}} {d}
        \\zlbench_requests_total{{target="{s}",proto="{s}",code="4xx"}} {d}
        \\zlbench_requests_total{{target="{s}",proto="{s}",code="5xx"}} {d}
        \\zlbench_requests_total{{target="{s}",proto="{s}",code="other"}} {d}
        \\
        \\# HELP zlbench_requests_failed_total Total number of failed requests by category
        \\# TYPE zlbench_requests_failed_total counter
        \\zlbench_requests_failed_total{{target="{s}",proto="{s}",reason="connect"}} {d}
        \\zlbench_requests_failed_total{{target="{s}",proto="{s}",reason="timeout"}} {d}
        \\zlbench_requests_failed_total{{target="{s}",proto="{s}",reason="read_write"}} {d}
        \\
    , .{
        t, p, agg.status_2xx,
        t, p, agg.status_3xx,
        t, p, agg.status_4xx,
        t, p, agg.status_5xx,
        t, p, agg.status_other,
        t, p, agg.errors_connect,
        t, p, agg.errors_timeout,
        t, p, agg.errors_read_write,
    });

    // 3. Latency Distribution & SLA
    try writer.print(
        \\# HELP zlbench_latency_seconds Request latency distribution in seconds
        \\# TYPE zlbench_latency_seconds summary
        \\zlbench_latency_seconds{{target="{s}",proto="{s}",quantile="0.5"}} {d:.6}
        \\zlbench_latency_seconds{{target="{s}",proto="{s}",quantile="0.9"}} {d:.6}
        \\zlbench_latency_seconds{{target="{s}",proto="{s}",quantile="0.99"}} {d:.6}
        \\zlbench_latency_seconds{{target="{s}",proto="{s}",quantile="0.999"}} {d:.6}
        \\zlbench_latency_seconds{{target="{s}",proto="{s}",quantile="1.0"}} {d:.6}
        \\zlbench_latency_seconds_min{{target="{s}",proto="{s}"}} {d:.6}
        \\zlbench_latency_seconds_sum{{target="{s}",proto="{s}"}} {d:.6}
        \\zlbench_latency_seconds_count{{target="{s}",proto="{s}"}} {d}
        \\
        \\# HELP zlbench_sla_pass Overall SLA pass status (1=PASS, 0=FAIL)
        \\# TYPE zlbench_sla_pass gauge
        \\zlbench_sla_pass{{target="{s}",proto="{s}"}} {d}
        \\
    , .{
        t, p, p50_s,
        t, p, p90_s,
        t, p, p99_s,
        t, p, p999_s,
        t, p, max_s,
        t, p, min_s,
        t, p, sum_s,
        t, p, agg.latency.count,
        t, p, if (meta.sla_pass) @as(u8, 1) else @as(u8, 0),
    });

    // 4. Native histogram: 让 histogram_quantile() 与跨实例聚合成为可能
    try writer.print(
        \\# HELP zlbench_latency_histogram_seconds Request latency histogram (cumulative le buckets) in seconds
        \\# TYPE zlbench_latency_histogram_seconds histogram
        \\
    , .{});
    for (HIST_BUCKETS) |b| {
        try writer.print(
            \\zlbench_latency_histogram_seconds_bucket{{target="{s}",proto="{s}",le="{s}"}} {d}
            \\
        , .{ t, p, b.label, cumulativeAtOrBelow(&agg.latency, b.le_ns) });
    }
    try writer.print(
        \\zlbench_latency_histogram_seconds_bucket{{target="{s}",proto="{s}",le="+Inf"}} {d}
        \\zlbench_latency_histogram_seconds_sum{{target="{s}",proto="{s}"}} {d:.6}
        \\zlbench_latency_histogram_seconds_count{{target="{s}",proto="{s}"}} {d}
        \\
    , .{
        t, p, agg.latency.count,
        t, p, sum_s,
        t, p, agg.latency.count,
    });
}

pub fn writeLadderPrometheus(writer: anytype, meta: report_mod.ReportMetadata, steps: []const report_mod.LadderStepData) !void {
    if (meta.environment) |env| try env.writePrometheus(writer);
    var ltbuf: [8192]u8 = undefined;
    var lpbuf: [64]u8 = undefined;
    const lt = try promEsc(&ltbuf, meta.target_url);
    const lp = try promEsc(&lpbuf, meta.proto);
    try writer.print(
        \\# HELP zlbench_ladder_step_qps Stepped ladder throughput per concurrency gradient
        \\# TYPE zlbench_ladder_step_qps gauge
        \\
    , .{});
    for (steps) |s| {
        try writer.print(
            \\zlbench_ladder_step_qps{{target="{s}",proto="{s}",concurrency="{d}"}} {d:.2}
            \\
        , .{ lt, lp, s.concurrency, s.qps });
    }

    try writer.print(
        \\# HELP zlbench_ladder_step_latency_p99_seconds Stepped ladder P99 latency per concurrency gradient
        \\# TYPE zlbench_ladder_step_latency_p99_seconds gauge
        \\
    , .{});
    for (steps) |s| {
        try writer.print(
            \\zlbench_ladder_step_latency_p99_seconds{{target="{s}",proto="{s}",concurrency="{d}"}} {d:.6}
            \\
        , .{ lt, lp, s.concurrency, s.p99_ms / 1000.0 });
    }

    try writer.print(
        \\# HELP zlbench_ladder_step_qps_stddev Stepped ladder throughput dispersion across repeats
        \\# TYPE zlbench_ladder_step_qps_stddev gauge
        \\
    , .{});
    for (steps) |s| {
        try writer.print(
            \\zlbench_ladder_step_qps_stddev{{target="{s}",proto="{s}",concurrency="{d}"}} {d:.2}
            \\
        , .{ lt, lp, s.concurrency, s.qps_stddev });
    }

    try writer.print(
        \\# HELP zlbench_ladder_step_p99_worst_seconds Worst single-run P99 latency per concurrency gradient
        \\# TYPE zlbench_ladder_step_p99_worst_seconds gauge
        \\
    , .{});
    for (steps) |s| {
        try writer.print(
            \\zlbench_ladder_step_p99_worst_seconds{{target="{s}",proto="{s}",concurrency="{d}"}} {d:.6}
            \\
        , .{ lt, lp, s.concurrency, s.p99_worst_ms / 1000.0 });
    }

    try writer.print(
        \\# HELP zlbench_ladder_step_sla_pass Stepped ladder SLA pass per step (1=PASS, 0=FAIL)
        \\# TYPE zlbench_ladder_step_sla_pass gauge
        \\
    , .{});
    for (steps) |s| {
        try writer.print(
            \\zlbench_ladder_step_sla_pass{{target="{s}",proto="{s}",concurrency="{d}"}} {d}
            \\
        , .{ lt, lp, s.concurrency, if (s.sla_pass) @as(u8, 1) else @as(u8, 0) });
    }

    // b5d：均值 QPS / P99 的 95% 置信半宽，用于判读档位差异是否真实
    try writer.print(
        \\# HELP zlbench_ladder_step_qps_ci95 Half-width of the 95% CI of mean QPS (t distribution)
        \\# TYPE zlbench_ladder_step_qps_ci95 gauge
        \\
    , .{});
    for (steps) |s| {
        try writer.print(
            \\zlbench_ladder_step_qps_ci95{{target="{s}",proto="{s}",concurrency="{d}"}} {d:.2}
            \\
        , .{ lt, lp, s.concurrency, s.qps_ci95 });
    }

    try writer.print(
        \\# HELP zlbench_ladder_step_p99_ci95 Half-width of the 95% CI of per-run P99 (milliseconds)
        \\# TYPE zlbench_ladder_step_p99_ci95 gauge
        \\
    , .{});
    for (steps) |s| {
        try writer.print(
            \\zlbench_ladder_step_p99_ci95{{target="{s}",proto="{s}",concurrency="{d}"}} {d:.2}
            \\
        , .{ lt, lp, s.concurrency, s.p99_ci95 });
    }

    // 相邻档位显著性：1=提升、0=平台（CI 重叠）、-1=退化；不可判定时不出样本
    try writer.print(
        \\# HELP zlbench_ladder_step_scaling_significant QPS change vs previous step at 95% CI (1=improved, 0=plateau, -1=regressed)
        \\# TYPE zlbench_ladder_step_scaling_significant gauge
        \\
    , .{});
    for (steps) |s| {
        if (trendValue(s.trend)) |v| {
            try writer.print(
                \\zlbench_ladder_step_scaling_significant{{target="{s}",proto="{s}",concurrency="{d}",trend="{s}"}} {d}
                \\
            , .{ lt, lp, s.concurrency, s.trend, v });
        }
    }
}

/// Trend 标签 → Prometheus 数值（无法判定时不输出样本，避免误读成 0="平台"）
fn trendValue(trend: []const u8) ?i8 {
    if (std.mem.eql(u8, trend, "improvement")) return 1;
    if (std.mem.eql(u8, trend, "plateau")) return 0;
    if (std.mem.eql(u8, trend, "regression")) return -1;
    return null;
}

pub fn writeGrafanaDashboard(writer: anytype) !void {
    const dashboard_json =
        \\{
        \\  "annotations": { "list": [] },
        \\  "editable": true,
        \\  "fiscalYearStartMonth": 0,
        \\  "graphTooltip": 1,
        \\  "id": null,
        \\  "links": [],
        \\  "liveNow": false,
        \\  "panels": [
        \\    {
        \\      "gridPos": { "h": 4, "w": 6, "x": 0, "y": 0 },
        \\      "id": 1,
        \\      "title": "Throughput (QPS)",
        \\      "type": "stat",
        \\      "targets": [{ "expr": "zlbench_qps", "format": "time_series" }],
        \\      "options": { "colorMode": "value", "graphMode": "area" }
        \\    },
        \\    {
        \\      "gridPos": { "h": 4, "w": 6, "x": 6, "y": 0 },
        \\      "id": 2,
        \\      "title": "P99 Latency",
        \\      "type": "stat",
        \\      "targets": [{ "expr": "zlbench_latency_seconds{quantile=\"0.99\"} * 1000", "format": "time_series" }],
        \\      "fieldConfig": { "defaults": { "unit": "ms" } }
        \\    },
        \\    {
        \\      "gridPos": { "h": 4, "w": 6, "x": 12, "y": 0 },
        \\      "id": 3,
        \\      "title": "Active Concurrency",
        \\      "type": "stat",
        \\      "targets": [{ "expr": "zlbench_concurrency_active", "format": "time_series" }]
        \\    },
        \\    {
        \\      "gridPos": { "h": 4, "w": 6, "x": 18, "y": 0 },
        \\      "id": 4,
        \\      "title": "SLA Verdict",
        \\      "type": "stat",
        \\      "targets": [{ "expr": "zlbench_sla_pass", "format": "time_series" }],
        \\      "fieldConfig": {
        \\        "defaults": {
        \\          "mappings": [
        \\            { "options": { "0": { "color": "red", "text": "FAIL" }, "1": { "color": "green", "text": "PASS" } }, "type": "value" }
        \\          ]
        \\        }
        \\      }
        \\    },
        \\    {
        \\      "gridPos": { "h": 8, "w": 12, "x": 0, "y": 4 },
        \\      "id": 5,
        \\      "title": "Throughput Over Concurrency Gradients",
        \\      "type": "timeseries",
        \\      "targets": [{ "expr": "zlbench_ladder_step_qps", "legendFormat": "{{concurrency}} conns" }]
        \\    },
        \\    {
        \\      "gridPos": { "h": 8, "w": 12, "x": 12, "y": 4 },
        \\      "id": 6,
        \\      "title": "Latency Distribution Quantiles",
        \\      "type": "timeseries",
        \\      "targets": [
        \\        { "expr": "zlbench_latency_seconds{quantile=\"0.5\"} * 1000", "legendFormat": "P50" },
        \\        { "expr": "zlbench_latency_seconds{quantile=\"0.9\"} * 1000", "legendFormat": "P90" },
        \\        { "expr": "zlbench_latency_seconds{quantile=\"0.99\"} * 1000", "legendFormat": "P99" }
        \\      ],
        \\      "fieldConfig": { "defaults": { "unit": "ms" } }
        \\    }
        \\  ],
        \\  "schemaVersion": 36,
        \\  "style": "dark",
        \\  "tags": ["zlbench", "performance", "sla"],
        \\  "time": { "from": "now-1h", "to": "now" },
        \\  "timepicker": { "refresh_intervals": ["1s", "5s", "10s"] },
        \\  "timezone": "browser",
        \\  "title": "ZLBench Performance & SLA Monitoring Dashboard",
        \\  "uid": "zlbench-main-dashboard",
        \\  "version": 1
        \\}
        \\
    ;
    try writer.writeAll(dashboard_json);
}

test "cumulativeAtOrBelow: 边界处不漏桶也不多算桶" {
    var h = metrics_mod.LatencyHistogram{};
    // 500us ×3（bucket 0）、1.5ms ×2、10ms ×1、20ms ×1
    for (0..3) |_| h.record(500_000);
    for (0..2) |_| h.record(1_500_000);
    h.record(10_000_000);
    h.record(20_000_000);

    try std.testing.expectEqual(@as(u64, 5), cumulativeAtOrBelow(&h, 2_000_000));
    // 10ms 恰好是桶边界：9.9~10ms 桶不含 10ms 观测，10ms 观测落在 [10ms,11ms)
    try std.testing.expectEqual(@as(u64, 5), cumulativeAtOrBelow(&h, 10_000_000));
    try std.testing.expectEqual(@as(u64, 6), cumulativeAtOrBelow(&h, 10_000_001));
    try std.testing.expectEqual(h.count, cumulativeAtOrBelow(&h, 30_000_000_000));
    try std.testing.expectEqual(@as(u64, 0), cumulativeAtOrBelow(&h, 0));
}

test "writeRunPrometheus: 直方图桶单调不减且以 +Inf 收口" {
    var agg = metrics_mod.AggregatedMetrics{};
    for (0..10) |_| agg.latency.record(300_000);
    for (0..5) |_| agg.latency.record(4_000_000);
    agg.requests_completed = 15;
    const meta = report_mod.ReportMetadata{
        .target_url = "http://127.0.0.1:8080/",
        .proto = "h1",
        .timestamp = "2026-01-01T00:00:00Z",
    };
    var bw = report_mod.BufferWriter{ .allocator = std.testing.allocator };
    defer bw.deinit();
    try writeRunPrometheus(&bw, meta, &agg);
    const out = bw.list.items;
    try std.testing.expect(std.mem.indexOf(u8, out, "zlbench_latency_histogram_seconds_bucket") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "le=\"+Inf\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "zlbench_latency_histogram_seconds_count") != null);
    // 4ms 观测不计入 le=0.002
    try std.testing.expect(std.mem.indexOf(u8, out, "le=\"0.002\"} 10") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "le=\"0.005\"} 15") != null);
}

test "prometheus: promEsc escapes backslash/quote/newline and fails closed on overflow" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("plain", try promEsc(&buf, "plain"));
    try std.testing.expectEqualStrings("a\\\\b", try promEsc(&buf, "a\\b")); // 单反斜杠 → 两个
    try std.testing.expectEqualStrings("q\\\"r", try promEsc(&buf, "q\"r"));
    try std.testing.expectEqualStrings("x\\ny", try promEsc(&buf, "x\ny"));
    var tiny: [3]u8 = undefined;
    try std.testing.expectError(error.LabelTooLong, promEsc(&tiny, "a\\b")); // 需 4 字节 > 3
}
