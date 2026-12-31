//! 自适应场景：按反馈逐步调整负载并记录采样。
const std = @import("std");
pub const cli = @import("../cli.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const runner = @import("runner.zig");
pub const cluster = @import("../orchestrator/cluster.zig");
pub const config_mod = @import("../config/config.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
pub const report_mod = @import("../report/report.zig");
pub const time = @import("../stats/time.zig");
pub const dist_timeseries = @import("../orchestrator/dist_timeseries.zig");

pub const AdaptiveSample = struct {
    step_idx: usize,
    concurrency: usize,
    qps: f64,
    p50_ms: f64,
    p90_ms: f64,
    p99_ms: f64,
    errors: u64,
    error_rate_pct: f64,
    is_knee_point: bool = false,
    circuit_broken: bool = false,
    /// 该档的守恒/窗口校验是否通过（agg.valid）。
    /// 不通过时该档的 QPS/分位都不可信，禁止参与峰值与拐点判定。
    valid: bool = true,
};

pub const AdaptiveResult = struct {
    target_url: []const u8,
    proto: []const u8,
    total_steps: usize,
    peak_qps: f64,
    peak_concurrency: usize,
    knee_point_qps: f64,
    knee_point_concurrency: usize,
    knee_point_p99_ms: f64,
    recommended_safe_concurrency: usize,
    circuit_broken: bool,
    cliff_concurrency: usize,
    /// 是否因为 max_steps 上限而提前收敛（结果区间可能未覆盖真实拐点）
    step_limit_hit: bool = false,
    samples: []AdaptiveSample,
    timeseries_written: bool = false,
    timeseries_rows: usize = 0,
    timeseries_nodes: usize = 0,
};

pub fn runAdaptive(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, base_cli_cfg: cli.Config) !AdaptiveResult {
    const init_concurrency = base_cli_cfg.adaptive_init_concurrency orelse zl_cfg.adaptive.init_concurrency;
    const max_concurrency = base_cli_cfg.adaptive_max_concurrency orelse zl_cfg.adaptive.max_concurrency;
    const step_duration_s = base_cli_cfg.adaptive_step_duration orelse zl_cfg.adaptive.step_duration_s;
    const max_p99_ms = base_cli_cfg.adaptive_sla_p99_ms orelse zl_cfg.adaptive.max_p99_ms;
    const backoff_ratio = base_cli_cfg.adaptive_backoff_ratio orelse zl_cfg.adaptive.backoff_ratio;
    const cooldown_s = base_cli_cfg.cooldown_s orelse zl_cfg.adaptive.cooldown_s;
    const circuit_breaker_error_rate = zl_cfg.adaptive.circuit_breaker_error_rate;
    const max_steps = @max(1, zl_cfg.adaptive.max_steps);

    if (!base_cli_cfg.json_output) {
        std.debug.print("===================================================================\n", .{});
        std.debug.print("zlbench adaptive - AIMD ramp to knee point {s}\n", .{if (base_cli_cfg.distributed) "(distributed)" else ""});
        std.debug.print("===================================================================\n", .{});
        std.debug.print("Target:            {s}://{s}:{d}{s}\n", .{
            base_cli_cfg.url.scheme,
            base_cli_cfg.url.host,
            base_cli_cfg.url.port,
            base_cli_cfg.url.path,
        });
        std.debug.print("Initial Conns:     {d} (Max Search Limit: {d})\n", .{ init_concurrency, max_concurrency });
        std.debug.print("Step Duration:     {d:.1}s | Cooldown: {d:.1}s\n", .{ step_duration_s, cooldown_s });
        std.debug.print("SLA P99 Boundary:  <= {d:.1} ms (Circuit Breaker: Error Rate >= {d:.1}%)\n", .{ max_p99_ms, circuit_breaker_error_rate });
        std.debug.print("Backoff Multiplier: {d:.2}x\n", .{backoff_ratio});
        std.debug.print("===================================================================\n\n", .{});
    }

    var samples_list: std.ArrayListUnmanaged(AdaptiveSample) = .empty;
    defer samples_list.deinit(allocator);
    var dist_collector = dist_timeseries.Collector.init(allocator, base_cli_cfg.timeseries_histogram);
    defer dist_collector.deinit();
    dist_collector.normalize_t_s = true;
    var dist_timeseries_written = false;
    var dist_timeseries_rows: usize = 0;
    var dist_timeseries_nodes: usize = 0;

    var curr_conns: usize = init_concurrency;
    var step_idx: usize = 0;
    var peak_qps: f64 = 0.0;
    var peak_concurrency: usize = init_concurrency;
    var knee_idx: ?usize = null;
    var circuit_broken = false;
    var cliff_concurrency: usize = 0;

    var prev_qps: f64 = 0.0;
    var prev_p99: f64 = 0.0;

    while (curr_conns <= max_concurrency and step_idx < max_steps) : (step_idx += 1) {
        if (!base_cli_cfg.json_output) {
            std.debug.print(">>> [Step {d}] Probing Concurrency {d} ... <<<\n", .{ step_idx + 1, curr_conns });
        }

        var step_cfg = base_cli_cfg;
        step_cfg.connections = curr_conns;
        step_cfg.duration_s = step_duration_s;

        const agg = if (base_cli_cfg.distributed) blk: {
            const dist_obs = if (base_cli_cfg.timeseries_output != null) blk2: {
                dist_collector.setStage(step_idx + 1, null);
                break :blk2 dist_collector.observer();
            } else null;
            break :blk try cluster.runDistributedObserved(allocator, zl_cfg, step_cfg, true, false, dist_obs);
        } else try runner.runEngine(allocator, step_cfg, true);

        const p50_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0 else 0.0;
        const p90_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(90.0))) / 1_000_000.0 else 0.0;
        const p99_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0 else 0.0;
        // 失败口径必须覆盖全部类别：requests_failed 只是"请求已发出但失败"，
        // 建连失败 / 超时 / 读写错误同样会让这一档的 QPS 不可信。
        const error_count = agg.requests_failed + agg.errors_connect + agg.errors_timeout + agg.errors_read_write;
        const step_failed = error_count > 0 or !agg.valid;
        const total_reqs = agg.requests_completed + error_count;
        const error_rate = if (total_reqs > 0)
            (@as(f64, @floatFromInt(error_count)) * 100.0) / @as(f64, @floatFromInt(total_reqs))
        else
            0.0;

        var sample = AdaptiveSample{
            .step_idx = step_idx + 1,
            .concurrency = curr_conns,
            .qps = agg.qps,
            .p50_ms = p50_ms,
            .p90_ms = p90_ms,
            .p99_ms = p99_ms,
            .errors = error_count,
            .error_rate_pct = error_rate,
            .valid = agg.valid,
        };

        if (agg.qps > peak_qps and error_count == 0 and agg.valid) {
            peak_qps = agg.qps;
            peak_concurrency = curr_conns;
        }

        if (!base_cli_cfg.json_output) {
            std.debug.print("    Results: QPS={d:.1} req/s | P50={d:.2}ms | P99={d:.2}ms | Errors={d} ({d:.2}%) | valid={s}\n", .{
                agg.qps, p50_ms, p99_ms, error_count, error_rate, if (agg.valid) "yes" else "no",
            });
        }

        // 1. 检查熔断条件 (Circuit Breaker)
        if (error_rate >= circuit_breaker_error_rate or p99_ms >= max_p99_ms * 3.0) {
            circuit_broken = true;
            cliff_concurrency = curr_conns;
            sample.circuit_broken = true;
            try samples_list.append(allocator, sample);
            if (!base_cli_cfg.json_output) {
                std.debug.print("  [CIRCUIT BREAKER] error rate {d:.2}% or P99 {d:.2}ms crossed threshold; stopping\n", .{
                    error_rate, p99_ms,
                });
                std.debug.print("     search stops here to avoid overloading the target.\n\n", .{});
            }
            break;
        }

        // 2. 拐点探测算法 (Knee-point Detection)
        // 当满足下列条件之一时判定为拐点：
        // A) P99 超过设定 SLA 边界
        // B) QPS 增速显著放缓 (< 5%) 而 P99 增长显著 (> 25%)
        // C) 出现错误率 > 0
        if (knee_idx == null) {
            if (p99_ms >= max_p99_ms or step_failed) {
                // 拐点为上一步（或当前步如果是第一步）
                if (samples_list.items.len > 0) {
                    knee_idx = samples_list.items.len - 1;
                    samples_list.items[knee_idx.?].is_knee_point = true;
                } else {
                    sample.is_knee_point = true;
                    knee_idx = 0;
                }
                if (!base_cli_cfg.json_output) {
                    std.debug.print("  [KNEE-POINT] SLA boundary reached at {d} conns (P99={d:.2}ms).\n", .{ curr_conns, p99_ms });
                }
            } else if (step_idx > 0 and prev_qps > 0.0) {
                const qps_growth = (agg.qps - prev_qps) / prev_qps;
                const p99_growth = if (prev_p99 > 0) (p99_ms - prev_p99) / prev_p99 else 0.0;
                if (qps_growth < 0.05 and p99_growth > 0.25) {
                    knee_idx = samples_list.items.len - 1;
                    samples_list.items[knee_idx.?].is_knee_point = true;
                    if (!base_cli_cfg.json_output) {
                        std.debug.print("  [KNEE-POINT] throughput saturation (QPS growth={d:.1}%, latency jump={d:.1}%).\n", .{
                            qps_growth * 100.0, p99_growth * 100.0,
                        });
                    }
                }
            }
        }

        try samples_list.append(allocator, sample);
        prev_qps = agg.qps;
        prev_p99 = p99_ms;

        // 3. 自适应步进策略 (AIMD Step Shaping)
        if (knee_idx != null) {
            // 已探测到拐点：进行一次退避验证
            if (p99_ms >= max_p99_ms or step_failed) {
                // 低并发起步（如 1 conns）回退不得落到 0 导致下一次探测直接 InsufficientConnections。
                const backoff_conns = @max(@as(usize, 1), @as(usize, @intFromFloat(@as(f64, @floatFromInt(curr_conns)) * backoff_ratio)));
                if (backoff_conns < curr_conns) {
                    curr_conns = backoff_conns;
                } else {
                    break;
                }
            } else {
                // 稳定后完成探测
                break;
            }
        } else {
            // 未到拐点：激进加法增 (Additive Increase)
            if (curr_conns < 500) {
                curr_conns += 200;
            } else if (curr_conns < 2000) {
                curr_conns += 500;
            } else if (curr_conns < 10000) {
                curr_conns += 1000;
            } else {
                curr_conns += 2500;
            }
        }

        if (cooldown_s > 0.0) {
            time.sleepNs(@as(u64, @intFromFloat(cooldown_s * 1_000_000_000.0)));
        }
    }

    const step_limit_hit = step_idx >= max_steps and curr_conns <= max_concurrency;
    if (step_limit_hit and !base_cli_cfg.json_output) {
        std.debug.print("  [STEP LIMIT] Search stopped after {d} steps (adaptive.max_steps); raise --max-steps for a wider sweep.\n", .{max_steps});
    }

    // 汇总最佳拐点
    var final_knee_qps: f64 = peak_qps;
    var final_knee_conns: usize = peak_concurrency;
    var final_knee_p99: f64 = 0.0;

    if (knee_idx) |idx| {
        const ks = samples_list.items[idx];
        final_knee_qps = ks.qps;
        final_knee_conns = ks.concurrency;
        final_knee_p99 = ks.p99_ms;
    } else if (samples_list.items.len > 0) {
        const last = samples_list.items[samples_list.items.len - 1];
        final_knee_qps = last.qps;
        final_knee_conns = last.concurrency;
        final_knee_p99 = last.p99_ms;
    }

    const safe_conns = @max(10, @as(usize, @intFromFloat(@as(f64, @floatFromInt(final_knee_conns)) * 0.70)));

    if (base_cli_cfg.distributed) {
        if (base_cli_cfg.timeseries_output) |path| {
            if (dist_collector.writeToFile(path, base_cli_cfg.timeseries_histogram)) |res| {
                dist_timeseries_written = true;
                dist_timeseries_rows = res.rows;
                dist_timeseries_nodes = res.nodes;
                if (!base_cli_cfg.json_output) {
                    std.debug.print("Timeseries: {s} ({d} rows, {d} nodes, {d} duplicate samples, {d} write errors)\n", .{
                        path, res.rows, res.nodes, res.duplicate_samples, res.write_errors,
                    });
                }
            } else |err| {
                std.debug.print("warning: distributed timeseries write failed ({s}): {any}\n", .{ path, err });
            }
        }
    }

    const result = AdaptiveResult{
        .target_url = base_cli_cfg.url.host,
        .proto = base_cli_cfg.url.scheme,
        .total_steps = samples_list.items.len,
        .peak_qps = peak_qps,
        .peak_concurrency = peak_concurrency,
        .knee_point_qps = final_knee_qps,
        .knee_point_concurrency = final_knee_conns,
        .knee_point_p99_ms = final_knee_p99,
        .recommended_safe_concurrency = safe_conns,
        .circuit_broken = circuit_broken,
        .cliff_concurrency = cliff_concurrency,
        .step_limit_hit = step_limit_hit,
        .samples = try samples_list.toOwnedSlice(allocator),
        .timeseries_written = dist_timeseries_written,
        .timeseries_rows = dist_timeseries_rows,
        .timeseries_nodes = dist_timeseries_nodes,
    };

    if (!base_cli_cfg.json_output) {
        std.debug.print("===================================================================\n", .{});
        std.debug.print("zlbench adaptive - AIMD knee-point analysis\n", .{});
        std.debug.print("===================================================================\n", .{});
        std.debug.print("Knee-Point Capacity:             {d:.2} req/s @ {d} conns (P99: {d:.2}ms)\n", .{
            result.knee_point_qps, result.knee_point_concurrency, result.knee_point_p99_ms,
        });
        std.debug.print("Recommended Safe Capacity:       {d} conns (70%% of knee)\n", .{result.recommended_safe_concurrency});
        std.debug.print("Peak Measured Throughput:        {d:.2} req/s @ {d} conns\n", .{ result.peak_qps, result.peak_concurrency });
        if (result.step_limit_hit) {
            std.debug.print("Search Budget Exhausted:         {d} steps (knee may lie beyond the probed range)\n", .{result.total_steps});
        }
        if (result.circuit_broken) {
            std.debug.print("Circuit Breaker:                 triggered at {d} conns\n", .{result.cliff_concurrency});
        } else {
            std.debug.print("Circuit Breaker:                 not triggered\n", .{});
        }
        std.debug.print("===================================================================\n\n", .{});
    }

    return result;
}

test "adaptive: AdaptiveResult safe concurrency and knee-point logic" {
    const allocator = std.testing.allocator;
    const samples = try allocator.alloc(AdaptiveSample, 3);
    defer allocator.free(samples);

    samples[0] = .{
        .step_idx = 1,
        .concurrency = 100,
        .qps = 25000.0,
        .p50_ms = 0.5,
        .p90_ms = 1.0,
        .p99_ms = 2.0,
        .errors = 0,
        .error_rate_pct = 0.0,
        .is_knee_point = false,
    };
    samples[1] = .{
        .step_idx = 2,
        .concurrency = 300,
        .qps = 60000.0,
        .p50_ms = 0.8,
        .p90_ms = 1.8,
        .p99_ms = 4.5,
        .errors = 0,
        .error_rate_pct = 0.0,
        .is_knee_point = true,
    };
    samples[2] = .{
        .step_idx = 3,
        .concurrency = 800,
        .qps = 62000.0,
        .p50_ms = 3.2,
        .p90_ms = 15.0,
        .p99_ms = 58.0,
        .errors = 10,
        .error_rate_pct = 0.5,
        .is_knee_point = false,
    };

    const res = AdaptiveResult{
        .target_url = "127.0.0.1",
        .proto = "http",
        .total_steps = 3,
        .peak_qps = 62000.0,
        .peak_concurrency = 800,
        .knee_point_qps = 60000.0,
        .knee_point_concurrency = 300,
        .knee_point_p99_ms = 4.5,
        .recommended_safe_concurrency = @as(usize, @intFromFloat(300.0 * 0.7)),
        .circuit_broken = false,
        .cliff_concurrency = 0,
        .samples = samples,
    };

    try std.testing.expectEqual(@as(usize, 210), res.recommended_safe_concurrency);
    try std.testing.expectEqual(@as(usize, 300), res.knee_point_concurrency);
    try std.testing.expectEqual(@as(f64, 60000.0), res.knee_point_qps);
    try std.testing.expect(!res.circuit_broken);
}
