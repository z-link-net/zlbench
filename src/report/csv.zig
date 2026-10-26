//! CSV 与 JUnit XML 报告格式导出。
//!
//! P2-11: 补充 CI/CD 管道友好的报告格式——CSV 用于电子表格/数据分析，
//! JUnit XML 用于 Jenkins/GitLab CI 的测试结果集成。

const std = @import("std");
pub const metrics = @import("../stats/metrics.zig");
pub const report = @import("report.zig");

/// 导出单次 run 结果为 CSV 格式
pub fn writeRunCsv(bw: *report.BufferWriter, meta: report.ReportMetadata, agg: *const metrics.AggregatedMetrics) !void {
    // CSV 表头
    try bw.print("timestamp,target_url,proto,duration_s,concurrency,workers,qps,throughput_mb_s,requests_sent,requests_completed,requests_failed,status_2xx,status_3xx,status_4xx,status_5xx,errors_connect,errors_timeout,errors_read_write,latency_p50_ms,latency_p90_ms,latency_p99_ms,latency_max_ms,sla_verdict,run_id,git_sha,sut_sha,host,kernel,cpu_model,cpu_count\n", .{});

    const p50_ms = @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0;
    const p90_ms = @as(f64, @floatFromInt(agg.latency.percentile(90.0))) / 1_000_000.0;
    const p99_ms = @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0;
    const max_ms = @as(f64, @floatFromInt(agg.latency.max_ns)) / 1_000_000.0;

    const env = meta.environment;
    try bw.print("{s},{s},{s},{d:.1},{d},{d},{d:.2},{d:.2},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d:.3},{d:.3},{d:.3},{d:.3},{s},{s},{s},{s},{s},{s},{s},{d}\n", .{
        meta.timestamp,
        meta.target_url,
        meta.proto,
        meta.duration_s,
        meta.concurrency,
        meta.workers,
        agg.qps,
        agg.throughput_mb_s,
        agg.requests_sent,
        agg.requests_completed,
        agg.requests_failed,
        agg.status_2xx,
        agg.status_3xx,
        agg.status_4xx,
        agg.status_5xx,
        agg.errors_connect,
        agg.errors_timeout,
        agg.errors_read_write,
        p50_ms,
        p90_ms,
        p99_ms,
        max_ms,
        meta.sla_verdict,
        if (env) |e| e.run_id.slice() else "",
        if (env) |e| e.git_sha.slice() else "",
        if (env) |e| e.sut_sha.slice() else "",
        if (env) |e| e.host.slice() else "",
        if (env) |e| e.kernel.slice() else "",
        if (env) |e| e.cpu_model.slice() else "",
        if (env) |e| e.cpu_count else 0,
    });
}

/// 导出阶梯压测结果为 CSV 格式
pub fn writeLadderCsv(bw: *report.BufferWriter, meta: report.ReportMetadata, steps: []const report.LadderStepData) !void {
    try bw.print("step,target_url,proto,concurrency,qps,p50_ms,p90_ms,p99_ms,errors,error_rate_pct,sla_pass\n", .{});

    for (steps, 0..) |s, i| {
        try bw.print("{d},{s},{s},{d},{d:.2},{d:.3},{d:.3},{d:.3},{d},{d:.4},{s}\n", .{
            i + 1,
            meta.target_url,
            meta.proto,
            s.concurrency,
            s.qps,
            s.p50_ms,
            s.p90_ms,
            s.p99_ms,
            s.errors,
            s.error_rate_pct,
            if (s.sla_pass) "PASS" else "FAIL",
        });
    }
}

/// 导出单次 run 结果为 JUnit XML 格式（CI 集成友好）
pub fn writeRunJunitXml(bw: *report.BufferWriter, meta: report.ReportMetadata, agg: *const metrics.AggregatedMetrics) !void {
    const p50_ms = @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0;
    const p99_ms = @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0;

    try bw.print("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n", .{});
    try bw.print("<testsuite name=\"zlbench\" tests=\"{d}\" failures=\"{d}\" errors=\"0\" time=\"{d:.1}\" timestamp=\"{s}\">\n", .{
        @as(usize, 1), // 1 test case
        @as(usize, if (meta.sla_pass) 0 else 1), // failures
        meta.duration_s,
        meta.timestamp,
    });

    // 性能基准测试用例
    try bw.print("  <testcase classname=\"zlbench.performance\" name=\"{s}_c{d}_{s}\" time=\"{d:.1}\">\n", .{
        meta.proto,
        meta.concurrency,
        meta.target_url,
        meta.duration_s,
    });

    // SLA 失败时输出 failure
    if (!meta.sla_pass) {
        try bw.print("    <failure message=\"SLA verdict: {s}\" type=\"PerformanceRegression\">\n", .{meta.sla_verdict});
        try bw.print("      QPS: {d:.2} | P50: {d:.3}ms | P99: {d:.3}ms | Errors: {d}\n", .{
            agg.qps, p50_ms, p99_ms, agg.requests_failed,
        });
        try bw.print("    </failure>\n", .{});
    }

    // 系统输出（性能数据作为标准输出附在 testcase 内）
    try bw.print("    <system-out>\n", .{});
    try bw.print("      target_url: {s}\n", .{meta.target_url});
    try bw.print("      protocol: {s}\n", .{meta.proto});
    try bw.print("      duration_s: {d:.1}\n", .{meta.duration_s});
    try bw.print("      concurrency: {d}\n", .{meta.concurrency});
    try bw.print("      qps: {d:.2}\n", .{agg.qps});
    try bw.print("      throughput_mb_s: {d:.2}\n", .{agg.throughput_mb_s});
    try bw.print("      requests_sent: {d}\n", .{agg.requests_sent});
    try bw.print("      requests_completed: {d}\n", .{agg.requests_completed});
    try bw.print("      requests_failed: {d}\n", .{agg.requests_failed});
    try bw.print("      status_2xx: {d}\n", .{agg.status_2xx});
    try bw.print("      status_3xx: {d}\n", .{agg.status_3xx});
    try bw.print("      status_4xx: {d}\n", .{agg.status_4xx});
    try bw.print("      status_5xx: {d}\n", .{agg.status_5xx});
    try bw.print("      latency_p50_ms: {d:.3}\n", .{p50_ms});
    try bw.print("      latency_p99_ms: {d:.3}\n", .{p99_ms});
    try bw.print("      errors_connect: {d}\n", .{agg.errors_connect});
    try bw.print("      errors_timeout: {d}\n", .{agg.errors_timeout});
    try bw.print("      errors_read_write: {d}\n", .{agg.errors_read_write});
    try bw.print("      sla_verdict: {s}\n", .{meta.sla_verdict});
    try bw.print("    </system-out>\n", .{});

    try bw.print("  </testcase>\n", .{});
    try bw.print("</testsuite>\n", .{});
}

/// 导出阶梯压测结果为 JUnit XML 格式
pub fn writeLadderJunitXml(bw: *report.BufferWriter, meta: report.ReportMetadata, steps: []const report.LadderStepData) !void {
    var failures: usize = 0;
    for (steps) |s| if (!s.sla_pass) {
        failures += 1;
    };

    try bw.print("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n", .{});
    try bw.print("<testsuite name=\"zlbench-ladder\" tests=\"{d}\" failures=\"{d}\" errors=\"0\" time=\"{d:.1}\" timestamp=\"{s}\">\n", .{
        steps.len,
        failures,
        meta.duration_s,
        meta.timestamp,
    });

    for (steps, 0..) |s, i| {
        try bw.print("  <testcase classname=\"zlbench.ladder\" name=\"step{d}_c{d}\" time=\"{d:.1}\">\n", .{
            i + 1,
            s.concurrency,
            meta.duration_s / @as(f64, @floatFromInt(steps.len)),
        });

        if (!s.sla_pass) {
            try bw.print("    <failure message=\"SLA failed at concurrency {d}\" type=\"PerformanceRegression\">\n", .{s.concurrency});
            try bw.print("      QPS: {d:.2} | P99: {d:.3}ms | Errors: {d} | ErrorRate: {d:.4}%\n", .{
                s.qps, s.p99_ms, s.errors, s.error_rate_pct,
            });
            try bw.print("    </failure>\n", .{});
        }

        try bw.print("    <system-out>\n", .{});
        try bw.print("      concurrency: {d}\n", .{s.concurrency});
        try bw.print("      qps: {d:.2}\n", .{s.qps});
        try bw.print("      p50_ms: {d:.3}\n", .{s.p50_ms});
        try bw.print("      p90_ms: {d:.3}\n", .{s.p90_ms});
        try bw.print("      p99_ms: {d:.3}\n", .{s.p99_ms});
        try bw.print("      errors: {d}\n", .{s.errors});
        try bw.print("      error_rate_pct: {d:.4}\n", .{s.error_rate_pct});
        try bw.print("    </system-out>\n", .{});
        try bw.print("  </testcase>\n", .{});
    }

    try bw.print("</testsuite>\n", .{});
}
