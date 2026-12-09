//! Markdown 报告生成：单轮运行指标表。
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

    const incomplete = if (meta.stability) |report| report.evidence_incomplete and std.mem.eql(u8, report.verdict, "INCOMPLETE") else false;
    const badge = if (meta.sla_pass) "🟢 **SLA PASSED**" else if (incomplete) "🟠 **SLA INCOMPLETE**" else "🔴 **SLA FAILED**";

    try writer.print(
        \\# 🚀 ZLBench Benchmark Report
        \\
        \\> **Target**: `{s}` | **Protocol**: `{s}` | **SLA Status**: {s}
        \\
        \\### 📊 Executive Summary
        \\
        \\| Metric | Value | Status |
        \\| :--- | :--- | :--- |
        \\| **Sample Validity** | {s} | {s} |
        \\| **Throughput (QPS)** | **{d:.2} req/s** | - |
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
        if (agg.valid and !agg.aborted) "Valid" else "Invalid",
        agg.validity_reason,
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

    if (meta.evidence_json) |evidence| {
        try writer.print("\n### Benchmark evidence (JSON)\n\n    {s}\n\n", .{evidence});
    }

    if (meta.stability) |stability| {
        try writer.print("\n### Stability report\n\n- Long-run verdict: **{s}**\n- Whole-run SLA: **{s}**\n- Sample coverage: {s}\n", .{
            stability.verdict,                                               if (stability.overall_sla_pass) "PASS" else "FAIL",
            if (stability.evidence_incomplete) "Incomplete" else "Complete",
        });
        if (stability.cluster_first_failure) |breach|
            try writer.print("- Cluster first breach: {s} at {d:.2}s\n", .{ @tagName(breach.reason), breach.elapsed_s });
        for (stability.endpoints) |endpoint| {
            if (endpoint.sample_loss) |loss|
                try writer.print("- Endpoint {d} sample loss: {s}\n", .{ endpoint.index, @tagName(loss) });
            if (endpoint.incomplete or endpoint.gaps > 0)
                try writer.print("- Endpoint {d}: incomplete coverage ({d} internal gaps)\n", .{ endpoint.index, endpoint.gaps });
            if (endpoint.first_failure) |breach|
                try writer.print("- Endpoint {d} first breach: {s} at {d:.2}s\n", .{ endpoint.index, @tagName(breach.reason), breach.elapsed_s });
        }
    }

    if (meta.environment) |env| {
        try writer.print(
            \\### 🖥️ Run Environment
            \\
            \\| Field | Value |
            \\| :--- | :--- |
            \\| **Run ID** | `{s}` |
            \\| **Timestamp (UTC)** | `{s}` |
            \\| **zlbench** | `v{s}` @ `{s}` |
            \\| **SUT commit** | `{s}` |
            \\| **Host / Kernel** | `{s}` / `{s}` |
            \\| **CPU** | `{s}` ({d} cores) |
            \\| **Memory** | `{d} GB` |
            \\| **sysctl** | `somaxconn={d}` `syn_backlog={d}` `netdev_backlog={d}` `rmem_max={d}KB` `wmem_max={d}KB` `port_range={s}` `tw_reuse={d}` |
            \\| **Generators** | `{s}` |
            \\
        , .{
            env.run_id.slice(),
            env.timestamp_utc.slice(),
            env.version.slice(),
            env.git_sha.slice(),
            if (env.sut_sha.slice().len > 0) env.sut_sha.slice() else "n/a",
            env.host.slice(),
            env.kernel.slice(),
            env.cpu_model.slice(),
            env.cpu_count,
            env.mem_total_kb / (1024 * 1024),
            env.somaxconn,
            env.tcp_max_syn_backlog,
            env.netdev_max_backlog,
            env.rmem_max_kb,
            env.wmem_max_kb,
            env.ip_local_port_range.slice(),
            env.tcp_tw_reuse,
            env.nodes.slice(),
        });
    }
}

/// ladder.zig 的 Trend 标签 → 报告人话
fn trendLabel(trend: []const u8) []const u8 {
    if (std.mem.eql(u8, trend, "improvement")) return "📈 improved";
    if (std.mem.eql(u8, trend, "plateau")) return "➡️ plateau";
    if (std.mem.eql(u8, trend, "regression")) return "📉 regressed";
    if (std.mem.eql(u8, trend, "baseline")) return "—";
    return "n/a";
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
        \\| Concurrency | QPS (95% CI) | QPS Spread (n) | P50 Latency | P90 Latency | P99 Latency (worst) | vs Prev (95% CI) | Errors | Error Rate | SLA Gate |
        \\| :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
        \\
    , .{ meta.target_url, meta.proto, badge });

    // 拐点：首个"相对上一档没有显著提升"的档位（与 ladder.zig 的判定同源，
    // 这里只做展示，不重复计算置信区间）
    var knee_conns: ?usize = null;
    for (steps) |s| {
        if (std.mem.eql(u8, s.trend, "plateau") or std.mem.eql(u8, s.trend, "regression")) {
            knee_conns = s.concurrency;
            break;
        }
    }

    for (steps) |s| {
        var ci_buf: [48]u8 = undefined;
        const ci_str = if (s.repeats >= 2)
            std.fmt.bufPrint(&ci_buf, "±{d:.2}", .{s.qps_ci95}) catch "n/a"
        else
            "n/a (n=1)";
        try writer.print(
            \\| **{d}** | **{d:.2}** {s} | `{d:.2}..{d:.2}` (n={d}, sd {d:.2}) | `{d:.2} ms` | `{d:.2} ms` | `{d:.2} ms` ({d:.2} ms) | {s} | `{d}` | `{d:.2}%` | {s} |
            \\
        , .{
            s.concurrency,
            s.qps,
            ci_str,
            s.qps_min,
            s.qps_max,
            s.repeats,
            s.qps_stddev,
            s.p50_ms,
            s.p90_ms,
            s.p99_ms,
            s.p99_worst_ms,
            trendLabel(s.trend),
            s.errors,
            s.error_rate_pct,
            if (s.sla_pass) "🟢 PASS" else "🔴 FAIL",
        });
    }

    if (knee_conns) |kc| {
        try writer.print(
            \\**Capacity knee**: throughput stops scaling beyond **{d} conns** (adjacent 95% CI overlap).
            \\
        , .{kc});
    } else if (steps.len > 0 and steps[0].repeats >= 2) {
        try writer.print(
            \\**Capacity knee**: none within the tested range (every step improved beyond the 95% CI).
            \\
        , .{});
    } else {
        try writer.print(
            \\**Capacity knee**: undetermined — `repeat = 1` gives no confidence interval.
            \\
        , .{});
    }

    try writer.print(
        \\
        \\---
        \\*Generated automatically by ZLBench High-Performance Commercial Test Platform.*
        \\
    , .{});
}
