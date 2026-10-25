const std = @import("std");
pub const cli = @import("../cli.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const runner = @import("runner.zig");
pub const cluster = @import("../orchestrator/cluster.zig");
pub const config_mod = @import("../config/config.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
pub const time = @import("../stats/time.zig");

pub const LadderStep = struct {
    concurrency: usize,
    qps: f64,
    p50_ms: f64,
    p90_ms: f64,
    p99_ms: f64,
    errors: u64,
    error_rate_pct: f64,
    sla_pass: bool,
};

pub fn runLadder(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, base_cli_cfg: cli.Config) !void {
    const gradients = zl_cfg.ladder.gradients;
    const duration_s = zl_cfg.ladder.duration_s;
    const cooldown_s = zl_cfg.ladder.cooldown_s;

    if (!base_cli_cfg.json_output) {
        std.debug.print("===================================================================\n", .{});
        std.debug.print("ZLBench Automated Ladder Stepped Benchmark {s}\n", .{if (base_cli_cfg.distributed) "(Distributed Cluster Mode)" else ""});
        std.debug.print("===================================================================\n", .{});
        std.debug.print("Target:         {s}://{s}:{d}{s}\n", .{
            base_cli_cfg.url.scheme,
            base_cli_cfg.url.host,
            base_cli_cfg.url.port,
            base_cli_cfg.url.path,
        });
        std.debug.print("Duration/step:  {d:.1}s (Cooldown: {d:.1}s)\n", .{ duration_s, cooldown_s });
        std.debug.print("Gradients:      ", .{});
        for (gradients, 0..) |g, idx| {
            std.debug.print("{d}{s}", .{ g, if (idx + 1 < gradients.len) ", " else "\n" });
        }
        std.debug.print("SLA Thresholds: Min QPS >= {d:.1}, Max P99 <= {d:.1}ms, Max Error <= {d:.2}%\n", .{
            zl_cfg.sla.min_qps,
            zl_cfg.sla.max_p99_ms,
            zl_cfg.sla.max_error_rate,
        });
        std.debug.print("===================================================================\n\n", .{});
    }

    var results: std.ArrayListUnmanaged(LadderStep) = .empty;
    defer results.deinit(allocator);

    var all_passed = true;

    for (gradients, 0..) |conns, idx| {
        if (!base_cli_cfg.json_output) {
            std.debug.print(">>> Step [{d}/{d}]: Target {d} Connections <<<\n", .{ idx + 1, gradients.len, conns });
        }

        var step_cfg = base_cli_cfg;
        step_cfg.connections = conns;
        step_cfg.duration_s = duration_s;

        const agg = if (base_cli_cfg.distributed)
            try cluster.runDistributed(allocator, zl_cfg, step_cfg, false)
        else
            try runner.runEngine(allocator, step_cfg, false);

        const p50_ms = @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0;
        const p90_ms = @as(f64, @floatFromInt(agg.latency.percentile(90.0))) / 1_000_000.0;
        const p99_ms = @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0;
        const error_count = agg.requests_failed;
        const total_requests = agg.requests_completed + agg.requests_failed;
        const error_rate_pct = if (total_requests > 0)
            (@as(f64, @floatFromInt(error_count)) * 100.0) / @as(f64, @floatFromInt(total_requests))
        else
            0.0;

        // SLA 门禁判定
        const sla_pass = agg.valid and
            agg.qps >= zl_cfg.sla.min_qps and
            p99_ms <= zl_cfg.sla.max_p99_ms and
            error_rate_pct <= zl_cfg.sla.max_error_rate;

        if (!sla_pass) all_passed = false;

        const step_res = LadderStep{
            .concurrency = conns,
            .qps = agg.qps,
            .p50_ms = p50_ms,
            .p90_ms = p90_ms,
            .p99_ms = p99_ms,
            .errors = error_count,
            .error_rate_pct = error_rate_pct,
            .sla_pass = sla_pass,
        };
        try results.append(allocator, step_res);

        if (!base_cli_cfg.json_output) {
            std.debug.print("    [{s}] QPS: {d:.2} | P50: {d:.2}ms | P99: {d:.2}ms | Errs: {d} ({d:.2}%) | SLA: {s}\n\n", .{
                if (sla_pass) "PASS" else "FAIL",
                agg.qps,
                p50_ms,
                p99_ms,
                error_count,
                error_rate_pct,
                if (sla_pass) "PASS" else "FAIL",
            });
        }

        if (cooldown_s > 0 and idx + 1 < gradients.len) {
            const cooldown_ns = @as(u64, @intFromFloat(cooldown_s * 1_000_000_000.0));
            time.sleepNs(cooldown_ns);
        }
    }

    if (base_cli_cfg.json_output) {
        metrics.printStdout("{{\n  \"scenario\": \"ladder\",\n  \"overall_sla\": \"{s}\",\n  \"steps\": [\n", .{if (all_passed) "PASS" else "FAIL"});
        for (results.items, 0..) |res, idx| {
            metrics.printStdout(
                \\    {{
                \\      "concurrency": {d},
                \\      "qps": {d:.2},
                \\      "p50_ms": {d:.2},
                \\      "p90_ms": {d:.2},
                \\      "p99_ms": {d:.2},
                \\      "errors": {d},
                \\      "error_rate_pct": {d:.2},
                \\      "sla_pass": {}
                \\    }}{s}
                \\
            , .{
                res.concurrency,
                res.qps,
                res.p50_ms,
                res.p90_ms,
                res.p99_ms,
                res.errors,
                res.error_rate_pct,
                res.sla_pass,
                if (idx + 1 < results.items.len) "," else "",
            });
        }
        metrics.printStdout("  ]\n}}\n", .{});
    } else {
        std.debug.print("====================================================================================\n", .{});
        std.debug.print("ZLBench Full Ladder Stepped Report\n", .{});
        std.debug.print("====================================================================================\n", .{});
        std.debug.print("{s:<12} | {s:<14} | {s:<12} | {s:<12} | {s:<10} | {s:<6}\n", .{
            "Concurrency",
            "Aggregated QPS",
            "P50 Latency",
            "P99 Latency",
            "Errors",
            "SLA",
        });
        std.debug.print("------------------------------------------------------------------------------------\n", .{});
        for (results.items) |res| {
            var qps_buf: [32]u8 = undefined;
            const qps_str = std.fmt.bufPrint(&qps_buf, "{d:.2}", .{res.qps}) catch "N/A";
            var p50_buf: [32]u8 = undefined;
            const p50_str = std.fmt.bufPrint(&p50_buf, "{d:.2} ms", .{res.p50_ms}) catch "N/A";
            var p99_buf: [32]u8 = undefined;
            const p99_str = std.fmt.bufPrint(&p99_buf, "{d:.2} ms", .{res.p99_ms}) catch "N/A";

            std.debug.print("{d:<12} | {s:<14} | {s:<12} | {s:<12} | {d:<10} | {s:<6}\n", .{
                res.concurrency,
                qps_str,
                p50_str,
                p99_str,
                res.errors,
                if (res.sla_pass) "PASS" else "FAIL",
            });
        }
        std.debug.print("====================================================================================\n", .{});
        std.debug.print("Overall Verdict: {s}\n", .{if (all_passed) "PASS" else "FAIL"});
    }

    if (base_cli_cfg.html_output != null or base_cli_cfg.prom_output != null or base_cli_cfg.markdown_output != null) {
        const report = @import("../report/report.zig");
        const meta = report.ReportMetadata{
            .target_url = base_cli_cfg.raw_url,
            .proto = @tagName(base_cli_cfg.proto),
            .sla_pass = all_passed,
            .sla_verdict = if (all_passed) "PASS" else "FAIL",
        };
        const step_data = try allocator.alloc(report.LadderStepData, results.items.len);
        defer allocator.free(step_data);
        for (results.items, 0..) |it, idx| {
            step_data[idx] = .{
                .concurrency = it.concurrency,
                .qps = it.qps,
                .p50_ms = it.p50_ms,
                .p90_ms = it.p90_ms,
                .p99_ms = it.p99_ms,
                .errors = it.errors,
                .error_rate_pct = it.error_rate_pct,
                .sla_pass = it.sla_pass,
            };
        }
        try report.exportLadderReports(allocator, base_cli_cfg.html_output, base_cli_cfg.prom_output, base_cli_cfg.markdown_output, meta, step_data);
    }

    if (!all_passed) std.process.exit(3);
}
