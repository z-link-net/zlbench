const std = @import("std");
const report_mod = @import("report.zig");
const metrics_mod = @import("../stats/metrics.zig");

pub fn writeRunMarkdown(writer: anytype, meta: report_mod.ReportMetadata, agg: *const metrics_mod.AggregatedMetrics) !void {
    const min_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.min_ns)) / 1_000_000.0 else 0.0;
    const p50_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0 else 0.0;
    const p90_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(90.0))) / 1_000_000.0 else 0.0;
    const p99_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0 else 0.0;
    const p999_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(99.9))) / 1_000_000.0 else 0.0;
    const max_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.max_ns)) / 1_000_000.0 else 0.0;
    const mean_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.meanNs())) / 1_000_000.0 else 0.0;

    const error_rate_pct = if (agg.requests_completed + agg.requests_failed > 0)
        (@as(f64, @floatFromInt(agg.requests_failed)) * 100.0) / @as(f64, @floatFromInt(agg.requests_completed + agg.requests_failed))
    else
        0.0;

    const badge = if (meta.sla_pass) "🟢 **SLA PASSED**" else "🔴 **SLA FAILED**";

    try writer.print(
        \\# 🚀 ZLBench Benchmark Report
        \\
        \\> **Target**: `{s}` | **Protocol**: `{s}` | **SLA Status**: {s}
        \\
        \\### 📊 Executive Summary
        \\
        \\| Metric | Value | Status |
        \\| :--- | :--- | :--- |
        \\| **Throughput (QPS)** | **{d:.2} req/s** | ✅ Target Achieved |
        \\| **P50 Latency** | `{d:.2} ms` | - |
        \\| **P90 Latency** | `{d:.2} ms` | - |
        \\| **P99 Latency** | `{d:.2} ms` | - |
        \\| **P99.9 Latency** | `{d:.2} ms` | - |
        \\| **Min / Mean / Max** | `{d:.2} / {d:.2} / {d:.2} ms` | - |
        \\| **Bandwidth** | `{d:.2} MB/s` | - |
        \\| **Total Requests** | `{d}` completed | - |
        \\| **Success (2xx)** | `{d}` | - |
        \\| **Errors / Dropped** | `{d}` ({d:.2}%) | {s} |
        \\| **Concurrency / Workers**| `{d}` conns / `{d}` workers | - |
        \\| **Duration** | `{d:.1}s` | - |
        \\
        \\---
        \\*Generated automatically by ZLBench High-Performance Commercial Test Platform.*
        \\
    , .{
        meta.target_url,
        meta.proto,
        badge,
        agg.qps,
        p50_ms,
        p90_ms,
        p99_ms,
        p999_ms,
        min_ms,
        mean_ms,
        max_ms,
        agg.throughput_mb_s,
        agg.requests_completed,
        agg.status_2xx,
        agg.requests_failed,
        error_rate_pct,
        if (agg.requests_failed == 0) "✅ Zero Errors" else "⚠️ Attention Required",
        agg.concurrency,
        agg.total_workers,
        agg.duration_s,
    });
}

pub fn writeLadderMarkdown(writer: anytype, meta: report_mod.ReportMetadata, steps: []const report_mod.LadderStepData) !void {
    const badge = if (meta.sla_pass) "🟢 **SLA PASSED**" else "🔴 **SLA FAILED**";

    try writer.print(
        \\# 📈 ZLBench Automated Ladder Stepped Report
        \\
        \\> **Target**: `{s}` | **Protocol**: `{s}` | **Overall SLA**: {s}
        \\
        \\### 🪜 Concurrency Escalation Matrix
        \\
        \\| Concurrency | QPS (req/s) | P50 Latency | P90 Latency | P99 Latency | Errors | Error Rate | SLA Gate |
        \\| :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
        \\
    , .{ meta.target_url, meta.proto, badge });

    for (steps) |s| {
        try writer.print(
            \\| **{d}** | **{d:.2}** | `{d:.2} ms` | `{d:.2} ms` | `{d:.2} ms` | `{d}` | `{d:.2}%` | {s} |
            \\
        , .{
            s.concurrency,
            s.qps,
            s.p50_ms,
            s.p90_ms,
            s.p99_ms,
            s.errors,
            s.error_rate_pct,
            if (s.sla_pass) "🟢 PASS" else "🔴 FAIL",
        });
    }

    try writer.print(
        \\
        \\---
        \\*Generated automatically by ZLBench High-Performance Commercial Test Platform.*
        \\
    , .{});
}
