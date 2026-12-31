//! 阶梯场景：按梯度升压并做统计显著性判定。
const std = @import("std");
const signals = @import("../signals.zig");
pub const cli = @import("../cli.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const runner = @import("runner.zig");
pub const cluster = @import("../orchestrator/cluster.zig");
pub const config_mod = @import("../config/config.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
pub const time = @import("../stats/time.zig");
pub const environ = @import("../stats/environ.zig");
pub const dist_timeseries = @import("../orchestrator/dist_timeseries.zig");

pub const LadderStep = struct {
    concurrency: usize,
    /// 本档实际重复次数
    repeats: usize,
    /// 多次重复的 QPS 均值（repeat=1 时即单点值）
    qps: f64,
    qps_min: f64,
    qps_max: f64,
    /// 样本标准差（n-1），repeat=1 时为 0
    qps_stddev: f64,
    /// QPS 均值的 95% 置信半宽（t 分布）；repeat=1 时为 0 = 无法估计
    qps_ci95: f64,
    /// 单次 P99 分布的 95% 置信半宽；repeat=1 时为 0 = 无法估计
    p99_ci95: f64,
    p50_ms: f64,
    p90_ms: f64,
    p99_ms: f64,
    /// 最差单次 P99 —— 门禁用保守口径，避免"平均遮住一次崩溃"
    p99_max_ms: f64,
    errors: u64,
    error_rate_pct: f64,
    sla_pass: bool,
    /// 该档失败后是否因 fail-fast 跳过了更高档位
    stopped_remaining: bool = false,
};

/// 样本标准差（n-1）。repeat=1 时无离散度可言，返回 0。
fn stddevOf(values: []const f64, mean: f64) f64 {
    if (values.len < 2) return 0.0;
    var acc: f64 = 0.0;
    for (values) |v| {
        const d = v - mean;
        acc += d * d;
    }
    return @sqrt(acc / @as(f64, @floatFromInt(values.len - 1)));
}

fn meanOf(values: []const f64) f64 {
    if (values.len == 0) return 0.0;
    var sum: f64 = 0.0;
    for (values) |v| sum += v;
    return sum / @as(f64, @floatFromInt(values.len));
}

/// 双侧 95% t 分布临界值（自由度 = n-1）。
/// 小样本必须用 t 而不是 1.96：n=3 时 t=4.303，用正态近似会把置信区间
/// 低估一半以上，于是把抖动当成"真实扩容收益"。
fn tCritical95(n: usize) f64 {
    return switch (n) {
        2 => 12.706,
        3 => 4.303,
        4 => 3.182,
        5 => 2.776,
        6 => 2.571,
        7 => 2.447,
        8 => 2.365,
        9 => 2.306,
        10 => 2.262,
        11 => 2.228,
        12 => 2.201,
        13 => 2.179,
        14 => 2.160,
        15 => 2.145,
        16 => 2.131,
        17 => 2.120,
        18 => 2.110,
        19 => 2.101,
        20 => 2.093,
        21 => 2.086,
        22 => 2.080,
        23 => 2.074,
        24 => 2.069,
        25 => 2.064,
        26 => 2.060,
        27 => 2.056,
        28 => 2.052,
        29 => 2.048,
        30 => 2.045,
        // n>30：正态近似误差 <1%，足够做拐点判定
        else => 1.96,
    };
}

/// 均值的 95% 置信半宽（mean ± ci95）。repeat<2 时返回 0 = 无法估计，
/// 下游必须据此退回点值口径，而不是宣称"零抖动"。
fn ci95Of(values: []const f64, mean: f64) f64 {
    if (values.len < 2) return 0.0;
    const sd = stddevOf(values, mean);
    return tCritical95(values.len) * sd / @sqrt(@as(f64, @floatFromInt(values.len)));
}

pub const Trend = enum { undetermined, improvement, plateau, regression };

/// 相对上一档 QPS 增益不足 5% 视为"没有实质扩容收益"。
/// 低于这个量级的抖动在压测里到处都是，把它叫做 scaling 会让报告失去判别力。
const MIN_GAIN_PCT: f64 = 5.0;

/// CI 半宽超过均值的 25% 时，区间本身已经宽到无法区分"提升"与"噪声"。
/// 这时必须说"测不准"而不是拿重叠的区间去宣布 plateau —— 后者在样本量不足
/// （如 --repeat 2）时会把 78% 的真实增长判成平台，属于会误导容量的错判。
const MAX_CI_RATIO: f64 = 0.25;

fn ciTooWide(step: LadderStep) bool {
    if (step.qps <= 0) return true;
    return step.qps_ci95 / step.qps > MAX_CI_RATIO;
}

/// 相邻档位显著性比较。三条判据按顺序生效：
///   1. 任一侧无区间或区间宽到无法判别 → undetermined（不猜）；
///   2. CI 完全不重叠 → 直接给出方向（最保守也最直观）；
///   3. 否则看相对增益：≥5% 算 improvement，≤-5% 算 regression，其余算 plateau。
/// 第 3 条是必要的：CI 重叠只说明"分不开"，不说明"没变化"；
/// 均值差 78% 但样本少导致 CI 重叠时，判 plateau 是明显错判。
fn compareSteps(prev: LadderStep, next: LadderStep) Trend {
    if (prev.repeats < 2 or next.repeats < 2) return .undetermined;
    if (ciTooWide(prev) or ciTooWide(next)) return .undetermined;

    const prev_lo = prev.qps - prev.qps_ci95;
    const prev_hi = prev.qps + prev.qps_ci95;
    const next_lo = next.qps - next.qps_ci95;
    const next_hi = next.qps + next.qps_ci95;
    if (next_lo > prev_hi) return .improvement;
    if (next_hi < prev_lo) return .regression;

    if (prev.qps <= 0) return .undetermined;
    const gain_pct = (next.qps - prev.qps) / prev.qps * 100.0;
    if (gain_pct >= MIN_GAIN_PCT) return .improvement;
    if (gain_pct <= -MIN_GAIN_PCT) return .regression;
    return .plateau;
}

pub const Knee = struct {
    /// 首个"没有实质提升"（平台/退化）的档位下标
    index: ?usize = null,
    /// 存在无法判别的相邻对（无 CI 或 CI 过宽）——此时绝不能输出拐点结论
    undetermined: bool = false,
};

/// 吞吐拐点：首个相对上一档没有实质提升的档位。
/// 任一对不可判别时置 undetermined 且不返回 index：宁可说"测不准"，
/// 也不要在噪声里挑一档当作容量上限。
fn kneeIndex(steps: []const LadderStep) Knee {
    if (steps.len < 2) return .{};
    var out = Knee{};
    for (steps[1..], 1..) |_, i| {
        switch (compareSteps(steps[i - 1], steps[i])) {
            .undetermined => out.undetermined = true,
            .improvement => {},
            .plateau, .regression => {
                if (out.undetermined) return out;
                out.index = i;
                return out;
            },
        }
    }
    return out;
}

pub fn runLadder(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, base_cli_cfg: cli.Config) !void {
    const gradients = zl_cfg.ladder.gradients;
    const duration_s = zl_cfg.ladder.duration_s;
    const cooldown_s = zl_cfg.ladder.cooldown_s;
    const repeat = @max(1, zl_cfg.ladder.repeat);
    const stop_on_fail = zl_cfg.ladder.stop_on_fail;

    if (!base_cli_cfg.json_output) {
        std.debug.print("===================================================================\n", .{});
        std.debug.print("zlbench ladder - stepped concurrency sweep {s}\n", .{if (base_cli_cfg.distributed) "(distributed)" else ""});
        std.debug.print("===================================================================\n", .{});
        std.debug.print("Target:         {s}://{s}:{d}{s}\n", .{
            base_cli_cfg.url.scheme,
            base_cli_cfg.url.host,
            base_cli_cfg.url.port,
            base_cli_cfg.url.path,
        });
        const total_s = @as(f64, @floatFromInt(gradients.len * repeat)) * (duration_s + cooldown_s);
        std.debug.print("Duration/step:  {d:.1}s x {d} repeat(s) (Cooldown: {d:.1}s, est. total {d:.0}s)\n", .{ duration_s, repeat, cooldown_s, total_s });
        std.debug.print("Gradients:      ", .{});
        for (gradients, 0..) |g, idx| {
            std.debug.print("{d}{s}", .{ g, if (idx + 1 < gradients.len) ", " else "\n" });
        }
        std.debug.print("Fail-fast:      {s} (stop climbing after the first SLA failure)\n", .{if (stop_on_fail) "on" else "off"});
        std.debug.print("SLA Thresholds: Min QPS >= {d:.1}, Max P99 <= {d:.1}ms, Max Error <= {d:.2}%\n", .{
            zl_cfg.sla.min_qps,
            zl_cfg.sla.max_p99_ms,
            zl_cfg.sla.max_error_rate,
        });
        std.debug.print("===================================================================\n\n", .{});
    }

    const srv_rec_mod = @import("../stats/server_sample_recorder.zig");
    var srv_stop = std.atomic.Value(bool).init(false);
    var srv_failed = std.atomic.Value(bool).init(false);
    var srv_samples = std.atomic.Value(u64).init(0);
    var srv_thread: ?std.Thread = null;
    var srv_recorder: srv_rec_mod.Recorder = undefined;
    if (base_cli_cfg.server_mgmt_socket != null and base_cli_cfg.server_timeseries_output != null) {
        srv_recorder = .{
            .allocator = allocator,
            .socket_path = base_cli_cfg.server_mgmt_socket.?,
            .output_path = base_cli_cfg.server_timeseries_output.?,
            .stop = &srv_stop,
            .failed = &srv_failed,
            .samples = &srv_samples,
        };
        srv_thread = std.Thread.spawn(.{}, srv_rec_mod.Recorder.run, .{&srv_recorder}) catch null;
    }
    defer if (srv_thread) |t| {
        srv_stop.store(true, .release);
        t.join();
    };
    var dist_collector = dist_timeseries.Collector.init(allocator, base_cli_cfg.timeseries_histogram);
    defer dist_collector.deinit();
    dist_collector.normalize_t_s = true;
    var dist_timeseries_written = false;
    var dist_timeseries_rows: usize = 0;

    var results: std.ArrayListUnmanaged(LadderStep) = .empty;
    defer results.deinit(allocator);

    var qps_vals = try allocator.alloc(f64, repeat);
    defer allocator.free(qps_vals);
    var p99_vals = try allocator.alloc(f64, repeat);
    defer allocator.free(p99_vals);

    var all_passed = true;
    var stopped_early = false;

    for (gradients, 0..) |conns, idx| {
        if (!base_cli_cfg.json_output) {
            std.debug.print(">>> Step [{d}/{d}]: Target {d} Connections ({d} repeat(s)) <<<\n", .{
                idx + 1, gradients.len, conns, repeat,
            });
        }

        if (signals.requested()) {
            std.debug.print("!!! 收到终止信号：ladder 提前结束（已完成 {d}/{d} 级，以下报表为部分阶梯）\n", .{ idx, gradients.len });
            break;
        }

        var step_cfg = base_cli_cfg;
        step_cfg.connections = conns;
        step_cfg.duration_s = duration_s;

        var pooled = metrics.LatencyHistogram{};
        var qps_sum: f64 = 0.0;
        var errors_total: u64 = 0;
        var requests_total: u64 = 0;
        var p99_peak: f64 = 0.0;
        var all_valid = true;

        for (0..repeat) |r| {
            if (r > 0 and cooldown_s > 0) {
                time.sleepNs(@as(u64, @intFromFloat(cooldown_s * 1_000_000_000.0)));
            }

            const agg = if (base_cli_cfg.distributed) blk: {
                const dist_obs = if (base_cli_cfg.timeseries_output != null) blk2: {
                    dist_collector.setStage(idx + 1, r + 1);
                    break :blk2 dist_collector.observer();
                } else null;
                break :blk try cluster.runDistributedObserved(allocator, zl_cfg, step_cfg, true, false, dist_obs);
            } else try runner.runEngine(allocator, step_cfg, true);

            const run_errors = agg.requests_failed + agg.errors_connect + agg.errors_timeout + agg.errors_read_write;
            qps_vals[r] = agg.qps;
            qps_sum += agg.qps;
            errors_total += run_errors;
            requests_total += agg.requests_completed + run_errors;
            all_valid = all_valid and agg.valid;
            pooled.merge(&agg.latency);

            const run_p99 = @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0;
            p99_vals[r] = run_p99;
            if (run_p99 > p99_peak) p99_peak = run_p99;

            if (!base_cli_cfg.json_output and repeat > 1) {
                std.debug.print("    run {d}/{d}: QPS {d:.1} | P99 {d:.2}ms | Errs {d} | valid {s}\n", .{
                    r + 1, repeat, agg.qps, run_p99, run_errors, if (agg.valid) "yes" else "no",
                });
            }
        }

        const qps_mean = qps_sum / @as(f64, @floatFromInt(repeat));
        var qps_min = qps_vals[0];
        var qps_max = qps_vals[0];
        for (qps_vals) |v| {
            if (v < qps_min) qps_min = v;
            if (v > qps_max) qps_max = v;
        }

        // 置信区间只对"多次重复"有意义：repeat=1 的 0 宽区间代表"无法估计"，
        // 报告与拐点判定都必须据此退回点值口径。
        const qps_sd = stddevOf(qps_vals, qps_mean);
        const qps_ci95 = ci95Of(qps_vals, qps_mean);
        const p99_ci95 = ci95Of(p99_vals, meanOf(p99_vals));

        const p50_ms = @as(f64, @floatFromInt(pooled.percentile(50.0))) / 1_000_000.0;
        const p90_ms = @as(f64, @floatFromInt(pooled.percentile(90.0))) / 1_000_000.0;
        const p99_ms = @as(f64, @floatFromInt(pooled.percentile(99.0))) / 1_000_000.0;
        const error_rate_pct = if (requests_total > 0)
            (@as(f64, @floatFromInt(errors_total)) * 100.0) / @as(f64, @floatFromInt(requests_total))
        else
            0.0;

        // 门禁口径：所有重复都必须守恒（all_valid），退化档位直接判 FAIL；
        // P99 用最差一次，QPS 用均值（均值低于门槛即说明整档容量不足）。
        const sla_pass = all_valid and
            qps_mean >= zl_cfg.sla.min_qps and
            p99_peak <= zl_cfg.sla.max_p99_ms and
            error_rate_pct <= zl_cfg.sla.max_error_rate;

        if (!sla_pass) all_passed = false;

        try results.append(allocator, .{
            .concurrency = conns,
            .repeats = repeat,
            .qps = qps_mean,
            .qps_min = qps_min,
            .qps_max = qps_max,
            .qps_stddev = qps_sd,
            .qps_ci95 = qps_ci95,
            .p99_ci95 = p99_ci95,
            .p50_ms = p50_ms,
            .p90_ms = p90_ms,
            .p99_ms = p99_ms,
            .p99_max_ms = p99_peak,
            .errors = errors_total,
            .error_rate_pct = error_rate_pct,
            .sla_pass = sla_pass,
        });

        if (!base_cli_cfg.json_output) {
            std.debug.print("    [{s}] QPS: {d:.2} (min {d:.2} / max {d:.2} / sd {d:.2} / ±95%CI {d:.2}) | P50: {d:.2}ms | P99: {d:.2}ms (worst {d:.2}ms) | Errs: {d} ({d:.2}%)\n\n", .{
                if (sla_pass) "PASS" else "FAIL",
                qps_mean,
                qps_min,
                qps_max,
                qps_sd,
                qps_ci95,
                p50_ms,
                p99_ms,
                p99_peak,
                errors_total,
                error_rate_pct,
            });
        }

        if (!sla_pass and stop_on_fail and idx + 1 < gradients.len) {
            stopped_early = true;
            results.items[results.items.len - 1].stopped_remaining = true;
            if (!base_cli_cfg.json_output) {
                std.debug.print("!!! Fail-fast: step at {d} conns violated SLA; skipping the remaining {d} step(s).\n", .{
                    conns, gradients.len - idx - 1,
                });
                std.debug.print("    (pass --keep-going to keep climbing past SLA failures)\n\n", .{});
            }
            break;
        }

        if (cooldown_s > 0 and idx + 1 < gradients.len) {
            time.sleepNs(@as(u64, @intFromFloat(cooldown_s * 1_000_000_000.0)));
        }
    }

    // 拐点判定（b5d）：只有相邻档位 QPS 的 95% 置信区间不重叠才算真实提升。
    // repeat=1 时区间宽度为 0（无法估计），此时不做判定，避免把噪声当扩容收益。
    const has_ci = results.items.len > 0 and results.items[0].repeats >= 2;
    const knee: Knee = if (has_ci) kneeIndex(results.items) else .{ .undetermined = true };
    var knee_buf: [192]u8 = undefined;
    const knee_json: []const u8 = if (knee.index) |ki|
        std.fmt.bufPrint(&knee_buf, "{{\"concurrency\": {d}, \"qps\": {d:.2}, \"trend\": \"{s}\"}}", .{
            results.items[ki].concurrency,
            results.items[ki].qps,
            @tagName(compareSteps(results.items[ki - 1], results.items[ki])),
        }) catch "null"
    else
        "null";

    if (base_cli_cfg.json_output) {
        metrics.printStdout("{{\n  \"scenario\": \"ladder\",\n  \"overall_sla\": \"{s}\",\n  \"fail_fast\": {s},\n  \"stopped_early\": {s},\n  \"repeat\": {d},\n  \"steps\": [\n", .{
            if (all_passed) "PASS" else "FAIL",
            if (stop_on_fail) "true" else "false",
            if (stopped_early) "true" else "false",
            repeat,
        });
        for (results.items, 0..) |res, idx| {
            metrics.printStdout("    {{\n      \"concurrency\": {d},\n      \"repeats\": {d},\n      \"qps\": {d:.2},\n      \"qps_min\": {d:.2},\n      \"qps_max\": {d:.2},\n      \"qps_stddev\": {d:.2},\n      \"qps_ci95\": {d:.2},\n      \"p50_ms\": {d:.2},\n      \"p90_ms\": {d:.2},\n      \"p99_ms\": {d:.2},\n      \"p99_worst_ms\": {d:.2},\n      \"p99_ci95\": {d:.2},\n      \"errors\": {d},\n      \"error_rate_pct\": {d:.2},\n      \"sla_pass\": {},\n      \"stopped_remaining\": {}\n    }}{s}\n", .{
                res.concurrency,
                res.repeats,
                res.qps,
                res.qps_min,
                res.qps_max,
                res.qps_stddev,
                res.qps_ci95,
                res.p50_ms,
                res.p90_ms,
                res.p99_ms,
                res.p99_max_ms,
                res.p99_ci95,
                res.errors,
                res.error_rate_pct,
                res.sla_pass,
                res.stopped_remaining,
                if (idx + 1 < results.items.len) "," else "",
            });
        }
        metrics.printStdout("  ],\n  \"capacity_knee\": {s}\n}}\n", .{knee_json});
    } else {
        std.debug.print("====================================================================================\n", .{});
        std.debug.print("ladder report\n", .{});
        std.debug.print("====================================================================================\n", .{});
        std.debug.print("{s:<12} | {s:<14} | {s:<34} | {s:<11} | {s:<11} | {s:<9} | {s:<6}\n", .{
            "Concurrency",
            "QPS (mean)",
            "QPS spread (min..max, sd)",
            "P50",
            "P99 (worst)",
            "Errors",
            "SLA",
        });
        std.debug.print("------------------------------------------------------------------------------------\n", .{});
        for (results.items) |res| {
            var qps_buf: [32]u8 = undefined;
            const qps_str = std.fmt.bufPrint(&qps_buf, "{d:.2}", .{res.qps}) catch "N/A";
            var spread_buf: [64]u8 = undefined;
            const spread_str = std.fmt.bufPrint(&spread_buf, "{d:.0}..{d:.0} (sd {d:.1}, ±{d:.0})", .{ res.qps_min, res.qps_max, res.qps_stddev, res.qps_ci95 }) catch "N/A";
            var p50_buf: [32]u8 = undefined;
            const p50_str = std.fmt.bufPrint(&p50_buf, "{d:.2} ms", .{res.p50_ms}) catch "N/A";
            var p99_buf: [32]u8 = undefined;
            const p99_str = std.fmt.bufPrint(&p99_buf, "{d:.2}/{d:.2} ms", .{ res.p99_ms, res.p99_max_ms }) catch "N/A";

            std.debug.print("{d:<12} | {s:<14} | {s:<34} | {s:<11} | {s:<11} | {d:<9} | {s:<6}\n", .{
                res.concurrency,
                qps_str,
                spread_str,
                p50_str,
                p99_str,
                res.errors,
                if (res.sla_pass) "PASS" else "FAIL",
            });
        }
        std.debug.print("====================================================================================\n", .{});
        std.debug.print("Overall Verdict: {s}\n", .{if (all_passed) "PASS" else "FAIL"});
        if (stopped_early) {
            std.debug.print("Note: fail-fast stopped the climb; the reported range ends at the first SLA-violating step.\n", .{});
        }
        std.debug.print("------------------------------------------------------------------------------------\n", .{});
        if (!has_ci) {
            std.debug.print("Capacity knee: undetermined — repeat=1 gives no confidence interval (use --repeat 3)\n", .{});
        } else if (knee.undetermined and knee.index == null) {
            std.debug.print(
                "Capacity knee: inconclusive — CI half-width exceeds {d:.0}% of mean (repeat={d}); " ++
                    "raise --repeat or lengthen --duration before claiming a capacity ceiling\n",
                .{ MAX_CI_RATIO * 100.0, results.items[0].repeats },
            );
        } else if (knee.index) |ki| {
            std.debug.print("Capacity knee: {d} conns ({d:.0} req/s) — scaling stops here ({s} vs {d} conns at 95% CI)\n", .{
                results.items[ki].concurrency,
                results.items[ki].qps,
                @tagName(compareSteps(results.items[ki - 1], results.items[ki])),
                results.items[ki - 1].concurrency,
            });
        } else {
            std.debug.print("Capacity knee: none in tested range — every step gained >= {d:.0}% (or was CI-separated)\n", .{MIN_GAIN_PCT});
        }
        if (has_ci) {
            std.debug.print("Scaling vs CI: ", .{});
            for (results.items[1..], 1..) |res, i| {
                std.debug.print("{d}->{d}: {s}{s}", .{
                    results.items[i - 1].concurrency,
                    res.concurrency,
                    @tagName(compareSteps(results.items[i - 1], res)),
                    if (i + 1 < results.items.len) " | " else "\n",
                });
            }
        }
    }

    if (srv_thread) |t| {
        srv_stop.store(true, .release);
        t.join();
        srv_thread = null;
        if (base_cli_cfg.server_timeseries_output) |sp| {
            if (!base_cli_cfg.json_output) std.debug.print("Server samples: {s} ({d} rows, failed={})\n", .{ sp, srv_samples.load(.monotonic), srv_failed.load(.acquire) });
        }
    }
    if (base_cli_cfg.distributed) {
        if (base_cli_cfg.timeseries_output) |path| {
            if (dist_collector.writeToFile(path, base_cli_cfg.timeseries_histogram)) |res| {
                dist_timeseries_written = true;
                dist_timeseries_rows = res.rows;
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

    if (base_cli_cfg.html_output != null or base_cli_cfg.prom_output != null or base_cli_cfg.markdown_output != null or base_cli_cfg.artifact_index_output != null) {
        const report = @import("../report/report.zig");
        const nodes_owned = if (base_cli_cfg.distributed) cluster.nodesDescription(allocator, &zl_cfg) catch null else null;
        defer if (nodes_owned) |n| allocator.free(n);
        const env = environ.Environment.capture(@tagName(base_cli_cfg.proto), nodes_owned orelse "local", base_cli_cfg.seed);
        const meta = report.ReportMetadata{
            .target_url = base_cli_cfg.raw_url,
            .proto = @tagName(base_cli_cfg.proto),
            .timestamp = env.timestamp_utc.slice(),
            .sla_pass = all_passed,
            .sla_verdict = if (all_passed) "PASS" else "FAIL",
            .environment = &env,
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
                .repeats = it.repeats,
                .qps_min = it.qps_min,
                .qps_max = it.qps_max,
                .qps_stddev = it.qps_stddev,
                .p99_worst_ms = it.p99_max_ms,
                .qps_ci95 = it.qps_ci95,
                .p99_ci95 = it.p99_ci95,
                .trend = if (idx == 0) "baseline" else @tagName(compareSteps(results.items[idx - 1], it)),
            };
        }
        try report.exportLadderReports(allocator, base_cli_cfg.html_output, base_cli_cfg.prom_output, base_cli_cfg.markdown_output, meta, step_data);
        if (base_cli_cfg.artifact_index_output) |index_path| {
            var peak_qps: f64 = 0;
            var max_p99: f64 = 0;
            var total_errors: u64 = 0;
            var total_completed: u64 = 0;
            for (results.items) |it| {
                peak_qps = @max(peak_qps, it.qps);
                max_p99 = @max(max_p99, it.p99_ms);
                total_errors +%= it.errors;
                total_completed +%= @as(u64, @intFromFloat(@max(0, it.qps * duration_s * @as(f64, @floatFromInt(it.repeats)))));
            }
            var coll = report.artifact_index.Collector{};
            coll.add("html", base_cli_cfg.html_output);
            coll.add("prometheus", base_cli_cfg.prom_output);
            coll.add("markdown", base_cli_cfg.markdown_output);
            if (dist_timeseries_written) coll.add("timeseries", base_cli_cfg.timeseries_output);
            if (base_cli_cfg.server_timeseries_output != null and !srv_failed.load(.acquire)) {
                coll.add("server_timeseries", base_cli_cfg.server_timeseries_output);
            }
            report.artifact_index.writeToFile(allocator, index_path, .{
                .run_id = env.run_id.slice(),
                .timestamp = env.timestamp_utc.slice(),
                .version = env.version.slice(),
                .git_sha = env.git_sha.slice(),
                .sut_sha = env.sut_sha.slice(),
                .nodes = env.nodes.slice(),
                .target_url = base_cli_cfg.raw_url,
                .proto = @tagName(base_cli_cfg.proto),
                .concurrency = if (results.items.len > 0) results.items[results.items.len - 1].concurrency else 0,
                .workers = zl_cfg.ladder.threads,
                .valid = all_passed,
                .validity_reason = if (all_passed) "ok" else "ladder_sla_fail",
                .qps = peak_qps,
                .p99_ms = max_p99,
                .requests_completed = total_completed,
                .requests_failed = total_errors,
                .status_2xx = total_completed -| total_errors,
                .errors_total = total_errors,
                .timeseries_rows = if (dist_timeseries_written) dist_timeseries_rows else 0,
                .artifacts = coll.slice(),
            }) catch |err| {
                std.debug.print("warning: artifact index write failed ({s}): {any}\n", .{ index_path, err });
            };
            if (!base_cli_cfg.json_output) std.debug.print("  [✓] Artifact index exported:        {s}\n", .{index_path});
        }
    }

    if (!all_passed) std.process.exit(3);
}

test "ci95Of: 小样本用 t 分布，repeat<2 无法估计" {
    const vals = [_]f64{ 100.0, 102.0, 98.0 };
    const mean = meanOf(&vals);
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), mean, 1e-9);
    // sd=2.0, t(3)=4.303 → 4.303*2/sqrt(3) ≈ 4.969
    try std.testing.expectApproxEqAbs(@as(f64, 4.969), ci95Of(&vals, mean), 0.01);
    try std.testing.expectEqual(@as(f64, 0.0), ci95Of(vals[0..1], 100.0));
    // n>30 回落正态近似
    try std.testing.expectApproxEqAbs(@as(f64, 1.96), tCritical95(100), 1e-9);
}

fn testStep(conns: usize, qps: f64, ci: f64, repeats: usize) LadderStep {
    return .{
        .concurrency = conns,
        .repeats = repeats,
        .qps = qps,
        .qps_min = qps,
        .qps_max = qps,
        .qps_stddev = 0,
        .qps_ci95 = ci,
        .p50_ms = 1,
        .p90_ms = 2,
        .p99_ms = 3,
        .p99_max_ms = 3,
        .p99_ci95 = 0,
        .errors = 0,
        .error_rate_pct = 0,
        .sla_pass = true,
    };
}

test "compareSteps: CI 分离或相对增益 >=5% 才算提升" {
    const base = testStep(100, 1000, 25, 3);
    // CI 完全不重叠 → 直接判提升
    try std.testing.expectEqual(Trend.improvement, compareSteps(base, testStep(200, 1200, 25, 3)));
    // CI 重叠但均值差 30%（区间内可重叠的上限附近）→ 仍必须判提升，不能叫平台
    try std.testing.expectEqual(Trend.improvement, compareSteps(testStep(100, 1000, 250, 3), testStep(200, 1300, 325, 3)));
    // 1020 与 base 的 1000±25 区间重叠且仅 +2% → 噪声内
    try std.testing.expectEqual(Trend.plateau, compareSteps(base, testStep(200, 1020, 25, 3)));
    try std.testing.expectEqual(Trend.regression, compareSteps(base, testStep(200, 900, 25, 3)));
    try std.testing.expectEqual(Trend.undetermined, compareSteps(testStep(100, 1000, 0, 1), testStep(200, 1200, 25, 3)));
    // CI 半宽 > 25% 均值 → 测不准，即使均值差很大也不得下结论
    try std.testing.expectEqual(Trend.undetermined, compareSteps(testStep(100, 1000, 400, 2), testStep(200, 1800, 500, 2)));
}

test "kneeIndex: 首个无实质提升档位即拐点，判别不了就不给拐点" {
    const plateau = [_]LadderStep{ testStep(100, 1000, 10, 3), testStep(200, 1500, 10, 3), testStep(400, 1510, 10, 3) };
    try std.testing.expectEqual(@as(?usize, 2), kneeIndex(&plateau).index);
    const still_scaling = [_]LadderStep{ testStep(100, 1000, 10, 3), testStep(200, 1500, 10, 3), testStep(400, 2000, 10, 3) };
    try std.testing.expectEqual(@as(?usize, null), kneeIndex(&still_scaling).index);
    try std.testing.expectEqual(@as(?usize, null), kneeIndex(plateau[0..1]).index);

    // 真实回归：8→16 涨 78%，但 n=2 的 CI 宽到 ±69% 均值 —— 必须报 inconclusive
    const noisy = [_]LadderStep{ testStep(8, 9754, 6734, 2), testStep(16, 17416, 28538, 2) };
    const nk = kneeIndex(&noisy);
    try std.testing.expect(nk.undetermined);
    try std.testing.expectEqual(@as(?usize, null), nk.index);
}

test "ladder: repeat=1 无置信区间，不参与拐点判定" {
    const single = [_]LadderStep{testStep(100, 1000, 0, 1)};
    try std.testing.expectEqual(Trend.undetermined, compareSteps(single[0], single[0]));
    const k = kneeIndex(&single);
    try std.testing.expectEqual(@as(?usize, null), k.index);
}
