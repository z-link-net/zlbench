const std = @import("std");
pub const cli = @import("../cli.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const runner = @import("runner.zig");
pub const cluster = @import("../orchestrator/cluster.zig");
pub const config_mod = @import("../config/config.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
pub const time = @import("../stats/time.zig");

pub const SoakSample = struct {
    sample_idx: usize,
    elapsed_s: f64,
    qps: f64,
    p50_ms: f64,
    p99_ms: f64,
    errors: u64,
};

pub fn runSoak(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, base_cli_cfg: cli.Config) !void {
    const duration_s = zl_cfg.soak.duration_s;
    const interval_s = zl_cfg.soak.interval_s;
    const conns = zl_cfg.soak.concurrency;

    const total_samples = @max(1, @as(usize, @intFromFloat(duration_s / interval_s)));

    if (!base_cli_cfg.json_output) {
        std.debug.print("===================================================================\n", .{});
        std.debug.print("ZLBench Long-Running Stability (Soak) Benchmark {s}\n", .{if (base_cli_cfg.distributed) "(Distributed Cluster Mode)" else ""});
        std.debug.print("===================================================================\n", .{});
        std.debug.print("Target:         {s}://{s}:{d}{s}\n", .{
            base_cli_cfg.url.scheme,
            base_cli_cfg.url.host,
            base_cli_cfg.url.port,
            base_cli_cfg.url.path,
        });
        std.debug.print("Total Duration: {d:.1}s ({d:.2} hours, {d} samples)\n", .{ duration_s, duration_s / 3600.0, total_samples });
        std.debug.print("Sample Period:  {d:.1}s\n", .{interval_s});
        std.debug.print("Concurrency:    {d} steady connections\n", .{conns});
        std.debug.print("SLA Thresholds: Min QPS >= {d:.1}, Max P99 <= {d:.1}ms, Max Error <= {d:.2}%\n", .{
            zl_cfg.sla.min_qps,
            zl_cfg.sla.max_p99_ms,
            zl_cfg.sla.max_error_rate,
        });
        std.debug.print("===================================================================\n\n", .{});
    }

    var samples: std.ArrayListUnmanaged(SoakSample) = .empty;
    defer samples.deinit(allocator);

    var all_passed = true;
    var cumulative_errors: u64 = 0;
    var cumulative_requests: u64 = 0;

    for (0..total_samples) |i| {
        var sample_cfg = base_cli_cfg;
        sample_cfg.connections = conns;
        sample_cfg.duration_s = interval_s;
        // P2-6: 连接复用——Soak 场景下保持连接不关闭，模拟真实长连接稳定性
        // 设置 keepalive_mode 标志，让引擎在压测结束后不主动关闭连接
        sample_cfg.keepalive_mode = true;

        const agg = if (base_cli_cfg.distributed)
            try cluster.runDistributed(allocator, zl_cfg, sample_cfg, true)
        else
            try runner.runEngine(allocator, sample_cfg, true);

        const p50_ms = @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0;
        const p99_ms = @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0;
        const error_count = agg.requests_failed;
        const total_requests = agg.requests_completed + agg.requests_failed;
        cumulative_requests += total_requests;
        cumulative_errors += error_count;

        const error_rate_pct = if (total_requests > 0)
            (@as(f64, @floatFromInt(error_count)) * 100.0) / @as(f64, @floatFromInt(total_requests))
        else
            0.0;

        const sla_pass = agg.valid and
            agg.qps >= zl_cfg.sla.min_qps and
            p99_ms <= zl_cfg.sla.max_p99_ms and
            error_rate_pct <= zl_cfg.sla.max_error_rate;

        if (!sla_pass) all_passed = false;

        const sample = SoakSample{
            .sample_idx = i + 1,
            .elapsed_s = @as(f64, @floatFromInt(i + 1)) * interval_s,
            .qps = agg.qps,
            .p50_ms = p50_ms,
            .p99_ms = p99_ms,
            .errors = error_count,
        };
        try samples.append(allocator, sample);

        if (!base_cli_cfg.json_output) {
            std.debug.print("[Sample {d:>3}/{d}] Elapsed: {d:>6.1}s | QPS: {d:>9.2} | P50: {d:>6.2}ms | P99: {d:>7.2}ms | Errs: {d:>3} | SLA: {s}\n", .{
                i + 1,
                total_samples,
                sample.elapsed_s,
                agg.qps,
                p50_ms,
                p99_ms,
                error_count,
                if (sla_pass) "PASS" else "FAIL",
            });
        }
    }

    const overall_error_rate = if (cumulative_requests > 0)
        (@as(f64, @floatFromInt(cumulative_errors)) * 100.0) / @as(f64, @floatFromInt(cumulative_requests))
    else
        0.0;

    if (overall_error_rate > zl_cfg.sla.max_error_rate) all_passed = false;

    if (base_cli_cfg.json_output) {
        metrics.printStdout("{{\n  \"scenario\": \"soak\",\n  \"duration_s\": {d:.1},\n  \"overall_sla\": \"{s}\",\n  \"cumulative_requests\": {d},\n  \"cumulative_errors\": {d},\n  \"overall_error_rate_pct\": {d:.2},\n  \"samples\": [\n", .{
            duration_s,
            if (all_passed) "PASS" else "FAIL",
            cumulative_requests,
            cumulative_errors,
            overall_error_rate,
        });
        for (samples.items, 0..) |s, idx| {
            metrics.printStdout(
                \\    {{
                \\      "sample": {d},
                \\      "elapsed_s": {d:.1},
                \\      "qps": {d:.2},
                \\      "p50_ms": {d:.2},
                \\      "p99_ms": {d:.2},
                \\      "errors": {d}
                \\    }}{s}
                \\
            , .{
                s.sample_idx,
                s.elapsed_s,
                s.qps,
                s.p50_ms,
                s.p99_ms,
                s.errors,
                if (idx + 1 < samples.items.len) "," else "",
            });
        }
        metrics.printStdout("  ]\n}}\n", .{});
    } else {
        std.debug.print("\n====================================================================================\n", .{});
        std.debug.print("ZLBench Soak Stability Summary\n", .{});
        std.debug.print("====================================================================================\n", .{});
        std.debug.print("Total Duration:        {d:.1}s\n", .{duration_s});
        std.debug.print("Total Requests:        {d}\n", .{cumulative_requests});
        std.debug.print("Total Errors:          {d} ({d:.2}%)\n", .{ cumulative_errors, overall_error_rate });
        std.debug.print("Overall SLA Verdict:   {s}\n", .{if (all_passed) "PASS" else "FAIL"});
        std.debug.print("====================================================================================\n", .{});
    }

    if (!all_passed) std.process.exit(3);
}
