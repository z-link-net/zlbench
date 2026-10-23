const std = @import("std");
const report_mod = @import("report.zig");
const metrics_mod = @import("../stats/metrics.zig");

pub fn writeRunPrometheus(writer: anytype, meta: report_mod.ReportMetadata, agg: *const metrics_mod.AggregatedMetrics) !void {
    const min_s = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.min_ns)) / 1_000_000_000.0 else 0.0;
    const p50_s = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000_000.0 else 0.0;
    const p90_s = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(90.0))) / 1_000_000_000.0 else 0.0;
    const p99_s = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000_000.0 else 0.0;
    const p999_s = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(99.9))) / 1_000_000_000.0 else 0.0;
    const max_s = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.max_ns)) / 1_000_000_000.0 else 0.0;
    const sum_s = @as(f64, @floatFromInt(agg.latency.sum_ns)) / 1_000_000_000.0;

    const t = meta.target_url;
    const p = meta.proto;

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
}

pub fn writeLadderPrometheus(writer: anytype, meta: report_mod.ReportMetadata, steps: []const report_mod.LadderStepData) !void {
    try writer.print(
        \\# HELP zlbench_ladder_step_qps Stepped ladder throughput per concurrency gradient
        \\# TYPE zlbench_ladder_step_qps gauge
        \\
    , .{});
    for (steps) |s| {
        try writer.print(
            \\zlbench_ladder_step_qps{{target="{s}",proto="{s}",concurrency="{d}"}} {d:.2}
            \\
        , .{ meta.target_url, meta.proto, s.concurrency, s.qps });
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
        , .{ meta.target_url, meta.proto, s.concurrency, s.p99_ms / 1000.0 });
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
        , .{ meta.target_url, meta.proto, s.concurrency, if (s.sla_pass) @as(u8, 1) else @as(u8, 0) });
    }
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
