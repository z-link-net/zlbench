//! 长稳场景：长时间运行并采集区间指标与饱和信号。
const std = @import("std");
pub const cli = @import("../cli.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const runner = @import("runner.zig");
pub const cluster = @import("../orchestrator/cluster.zig");
pub const config_mod = @import("../config/config.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
pub const time = @import("../stats/time.zig");
pub const environ = @import("../stats/environ.zig");
pub const proc_sample = @import("../stats/proc_sample.zig");
pub const timeseries = @import("../report/timeseries.zig");
pub const dist_timeseries = @import("../orchestrator/dist_timeseries.zig");
pub const saturation = @import("../stats/saturation.zig");

/// 单个稳定性采样窗口。
///
/// 采样口径（重要）：
/// * `qps/requests/errors/error_rate_pct` 是【区间增量】——来自 runner 的原子
///   进度计数器，压测进行中读取无锁无竞争。
/// * 延迟分位只出现在 `SoakRunTotal`，是整个测量窗口的聚合直方图结果；区间内
///   不解并发直方图，避免与数据面单写者竞争（宁缺毋滥，不给假分位）。
pub const SoakSample = struct {
    sample_idx: usize,
    elapsed_s: f64,
    interval_s: f64,
    qps: f64,
    requests: u64,
    errors: u64,
    error_rate_pct: f64,
    rss_kb: u64,
    open_fds: u64,
    /// 本区间延迟分位（0 = 本区间未采集到，例如分布式/ws/grpc 路径）
    p50_ms: f64 = 0,
    p99_ms: f64 = 0,
    /// 发压进程 CPU 占用（100 = 占满 1 核）
    cpu_pct: f64 = 0,
};

/// 整轮汇总（含聚合直方图分位值）
pub const SoakRunTotal = struct {
    requests: u64,
    errors: u64,
    error_rate_pct: f64,
    qps: f64,
    p50_ms: f64,
    p90_ms: f64,
    p99_ms: f64,
    valid: bool,
    validity_reason: []const u8,
};

/// 区间采样累加器：作为 runner.SampleHook.ctx 传入。
const Sampler = struct {
    allocator: std.mem.Allocator,
    samples: std.ArrayListUnmanaged(SoakSample) = .empty,
    min_qps: f64 = 0.0,
    max_error_rate_pct: f64 = 0.0,
    total_samples: usize = 0,
    live: bool = false,
    sla_failures: usize = 0,
    first_rss_kb: u64 = 0,
    max_rss_kb: u64 = 0,
    first_fds: u64 = 0,
    max_fds: u64 = 0,
    /// 可选的时序落盘目标（--timeseries）；写失败不打断长稳
    sink: ?*timeseries.Sink = null,
    /// 客户端饱和监控（长稳最需要：几小时后到底是 SUT 退化还是发压机累了）
    monitor: ?*saturation.Monitor = null,

    fn record(self: *Sampler, s: runner.ProgressSample) void {
        // runner 已在同一 tick 采过 /proc，直接用；只有走分布式/ws/grpc 兜底路径
        // （没有区间采样）时才自己读一次。
        const rss_kb = if (s.rss_kb > 0) s.rss_kb else proc_sample.readRssKb();
        const fds = if (s.fds > 0) s.fds else proc_sample.countOpenFds();
        const p50_ms = @as(f64, @floatFromInt(s.p50_ns)) / 1_000_000.0;
        const p99_ms = @as(f64, @floatFromInt(s.p99_ns)) / 1_000_000.0;
        const terminal = s.delta_requests + s.delta_errors;
        const err_pct = if (terminal > 0)
            (@as(f64, @floatFromInt(s.delta_errors)) * 100.0) / @as(f64, @floatFromInt(terminal))
        else
            0.0;
        const qps = if (s.interval_s > 0)
            @as(f64, @floatFromInt(s.delta_requests)) / s.interval_s
        else
            0.0;

        if (rss_kb > 0) {
            if (self.first_rss_kb == 0) self.first_rss_kb = rss_kb;
            if (rss_kb > self.max_rss_kb) self.max_rss_kb = rss_kb;
        }
        if (fds > 0) {
            if (self.first_fds == 0) self.first_fds = fds;
            if (fds > self.max_fds) self.max_fds = fds;
        }

        const sla_pass = qps >= self.min_qps and err_pct <= self.max_error_rate_pct;
        if (!sla_pass) self.sla_failures += 1;

        self.samples.append(self.allocator, .{
            .sample_idx = self.samples.items.len + 1,
            .elapsed_s = s.elapsed_s,
            .interval_s = s.interval_s,
            .qps = qps,
            .requests = s.delta_requests,
            .errors = s.delta_errors,
            .error_rate_pct = err_pct,
            .rss_kb = rss_kb,
            .open_fds = fds,
            .p50_ms = p50_ms,
            .p99_ms = p99_ms,
            .cpu_pct = s.cpu_pct,
        }) catch return;

        if (self.monitor) |m| m.observe(.{
            .interval_s = s.interval_s,
            .delta_requests = s.delta_requests,
            .cpu_pct = s.cpu_pct,
            .rss_kb = rss_kb,
            .fds = fds,
            .softnet_drops = s.softnet_drops,
            .retrans_segs = s.retrans_segs,
        });

        if (self.sink) |sink| {
            sink.emit(.{
                .t_s = s.elapsed_s,
                .interval_s = s.interval_s,
                .qps = qps,
                .requests = s.delta_requests,
                .errors = s.delta_errors,
                .bytes = s.delta_bytes,
                .p50_ns = s.p50_ns,
                .p99_ns = s.p99_ns,
                .rss_kb = rss_kb,
                .fds = fds,
                .cpu_pct = s.cpu_pct,
            });
        }

        if (!self.live) return;
        const growth_pct = if (self.first_rss_kb > 0)
            (@as(f64, @floatFromInt(rss_kb)) - @as(f64, @floatFromInt(self.first_rss_kb))) * 100.0 /
                @as(f64, @floatFromInt(self.first_rss_kb))
        else
            0.0;
        std.debug.print("[Sample {d:>3}/{d}] Elapsed {d:>8.1}s | QPS {d:>9.1} | P99 {d:>7.2}ms | Reqs {d:>9} | Errs {d} ({d:.2}%) | RSS {d} MB (drift {d:.1}%) | FDs {d} | CPU {d:.0}% | {s}\n", .{
            self.samples.items.len,
            self.total_samples,
            s.elapsed_s,
            qps,
            p99_ms,
            s.delta_requests,
            s.delta_errors,
            err_pct,
            rss_kb / 1024,
            growth_pct,
            fds,
            s.cpu_pct,
            if (sla_pass) "PASS" else "FAIL",
        });
    }

    fn onSample(ctx: *anyopaque, s: runner.ProgressSample) void {
        const self: *Sampler = @ptrCast(@alignCast(ctx));
        self.record(s);
    }
};

pub fn runSoak(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, base_cli_cfg: cli.Config) !void {
    const duration_s = zl_cfg.soak.duration_s;
    const interval_s = @max(1.0, zl_cfg.soak.interval_s);
    const conns = zl_cfg.soak.concurrency;
    const total_samples = @max(1, @as(usize, @intFromFloat(duration_s / interval_s)));
    const max_rss_growth_pct = zl_cfg.soak.max_rss_growth_pct;

    if (!base_cli_cfg.json_output) {
        std.debug.print("===================================================================\n", .{});
        std.debug.print("zlbench soak - steady-concurrency soak {s}\n", .{if (base_cli_cfg.distributed) "(distributed)" else ""});
        std.debug.print("===================================================================\n", .{});
        std.debug.print("Target:         {s}://{s}:{d}{s}\n", .{
            base_cli_cfg.url.scheme,
            base_cli_cfg.url.host,
            base_cli_cfg.url.port,
            base_cli_cfg.url.path,
        });
        std.debug.print("Total Duration: {d:.1}s ({d:.2} hours, {d} samples)\n", .{ duration_s, duration_s / 3600.0, total_samples });
        std.debug.print("Sample Period:  {d:.1}s\n", .{interval_s});
        std.debug.print("Concurrency:    {d} steady connections (held for the whole duration)\n", .{conns});
        if (base_cli_cfg.distributed) {
            std.debug.print("Sampling:       single continuous run per node (interval breakdown unavailable)\n", .{});
        } else {
            std.debug.print("Sampling:       single continuous run, interval counters from atomic progress rings\n", .{});
        }
        std.debug.print("SLA Thresholds: Min QPS >= {d:.1}, Max P99 <= {d:.1}ms, Max Error <= {d:.2}%\n", .{
            zl_cfg.sla.min_qps,
            zl_cfg.sla.max_p99_ms,
            zl_cfg.sla.max_error_rate,
        });
        if (max_rss_growth_pct > 0.0) {
            std.debug.print("RSS Gate:       Max growth <= {d:.1}% (over first sample)\n", .{max_rss_growth_pct});
        }
        std.debug.print("===================================================================\n\n", .{});
    }

    // P3-2: 长稳是"时序曲线"最有价值的场景（数小时里哪一段开始劣化）。
    // 单机走本地 Sampler；distributed 通过节点 live 遥测逐秒采集。
    var ts_sink: ?timeseries.Sink = null;
    if (base_cli_cfg.timeseries_output) |path| {
        if (!base_cli_cfg.distributed) {
            ts_sink = try timeseries.Sink.open(allocator, path);
        }
    }
    defer if (ts_sink) |*s| s.close();
    var dist_collector = dist_timeseries.Collector.init(allocator, base_cli_cfg.timeseries_histogram);
    defer dist_collector.deinit();
    var dist_timeseries_written = false;
    var dist_timeseries_rows: usize = 0;
    var dist_timeseries_nodes: usize = 0;

    var sat_monitor = saturation.Monitor.init(base_cli_cfg.proto != .h3);
    var sampler = Sampler{
        .allocator = allocator,
        .min_qps = zl_cfg.sla.min_qps,
        .max_error_rate_pct = zl_cfg.sla.max_error_rate,
        .total_samples = total_samples,
        .live = !base_cli_cfg.json_output,
        .sink = if (ts_sink != null) &ts_sink.? else null,
        .monitor = if (base_cli_cfg.distributed) null else &sat_monitor,
    };
    defer sampler.samples.deinit(allocator);

    // 一次连续 run：worker 与 TCP/TLS 连接在整个 duration 内常驻，
    // 不再按区间重建（重建会把每次握手/慢启动成本重复计入每档区间）。
    var run_cfg = base_cli_cfg;
    run_cfg.connections = conns;
    run_cfg.duration_s = duration_s;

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

    var sampled_in_run = true;
    const agg = if (base_cli_cfg.distributed) blk: {
        sampled_in_run = false;
        const dist_obs = if (base_cli_cfg.timeseries_output != null) dist_collector.observer() else null;
        break :blk try cluster.runDistributedObserved(allocator, zl_cfg, run_cfg, true, false, dist_obs);
    } else blk: {
        // ws/grpc 走独立执行器，不支持区间回调：退化为单样本（见下方补齐）。
        if (run_cfg.proto == .ws or run_cfg.proto == .grpc) sampled_in_run = false;
        break :blk try runner.runEngineWithHook(allocator, run_cfg, true, .{
            .ctx = @ptrCast(&sampler),
            .interval_s = interval_s,
            .on_sample = Sampler.onSample,
        });
    };
    if (srv_thread) |t| {
        srv_stop.store(true, .release);
        t.join();
        srv_thread = null;
    }
    if (base_cli_cfg.distributed) {
        if (base_cli_cfg.timeseries_output) |path| {
            if (dist_collector.writeToFile(path, base_cli_cfg.timeseries_histogram)) |res| {
                dist_timeseries_written = true;
                dist_timeseries_rows = res.rows;
                dist_timeseries_nodes = res.nodes;
                if (!base_cli_cfg.json_output) {
                    std.debug.print("Timeseries:            {s} ({d} rows, {d} nodes, {d} duplicate samples, {d} write errors)\n", .{
                        path, res.rows, res.nodes, res.duplicate_samples, res.write_errors,
                    });
                }
            } else |err| {
                std.debug.print("warning: distributed timeseries write failed ({s}): {any}\n", .{ path, err });
            }
        }
    }

    // 错误总数必须覆盖全部失败类别：requests_failed 只统计"请求已发出但失败"，
    // 建连失败 / 超时 / 读写错误原先被 soak 漏掉，导致长稳里"零错误"假通过。
    const run_errors = agg.requests_failed + agg.errors_connect + agg.errors_timeout + agg.errors_read_write;
    const terminal = agg.requests_completed + run_errors;
    const run_total = SoakRunTotal{
        .requests = agg.requests_completed,
        .errors = run_errors,
        .error_rate_pct = if (terminal > 0)
            (@as(f64, @floatFromInt(run_errors)) * 100.0) / @as(f64, @floatFromInt(terminal))
        else
            0.0,
        .qps = agg.qps,
        .p50_ms = @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0,
        .p90_ms = @as(f64, @floatFromInt(agg.latency.percentile(90.0))) / 1_000_000.0,
        .p99_ms = @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0,
        .valid = agg.valid,
        .validity_reason = agg.validity_reason,
    };

    if (sampler.samples.items.len == 0) {
        // 分布式 / ws / grpc，或 duration < interval：输出一个覆盖整轮的样本，
        // 而不是伪造区间曲线。
        sampler.record(.{
            .elapsed_s = duration_s,
            .interval_s = duration_s,
            .delta_requests = run_total.requests,
            .delta_errors = run_total.errors,
            .delta_bytes = agg.bytes_received,
            .total_requests = run_total.requests,
            .total_errors = run_total.errors,
        });
    }

    var rss_growth_pct: f64 = 0.0;
    if (sampler.first_rss_kb > 0 and sampler.max_rss_kb >= sampler.first_rss_kb) {
        rss_growth_pct = (@as(f64, @floatFromInt(sampler.max_rss_kb)) - @as(f64, @floatFromInt(sampler.first_rss_kb))) *
            100.0 / @as(f64, @floatFromInt(sampler.first_rss_kb));
    }

    var all_passed = run_total.valid and
        run_total.qps >= zl_cfg.sla.min_qps and
        run_total.p99_ms <= zl_cfg.sla.max_p99_ms and
        run_total.error_rate_pct <= zl_cfg.sla.max_error_rate and
        sampler.sla_failures == 0;
    if (max_rss_growth_pct > 0.0 and rss_growth_pct > max_rss_growth_pct) all_passed = false;

    // P2-3: 发压机自身饱和时，长稳的 QPS/p99 曲线反映的是客户端天花板
    if (!base_cli_cfg.distributed) {
        sat_monitor.observeWorkerWindow(agg.generator.worker_cpu_max_pct, agg.generator.busiest_worker_window_s);
    }
    const sat_level = sat_monitor.level();
    var client_buf: [192]u8 = undefined;
    const client_txt = if (sat_monitor.samples == 0) "n/a" else sat_monitor.summary(&client_buf);
    if (sat_level == .critical) all_passed = false;

    const verdict = if (all_passed) "PASS" else "FAIL";
    const sampling_mode = if (sampled_in_run) "interval" else "run_total";

    const nodes_owned = if (base_cli_cfg.distributed) cluster.nodesDescription(allocator, &zl_cfg) catch null else null;
    defer if (nodes_owned) |n| allocator.free(n);
    const env = environ.Environment.capture(@tagName(base_cli_cfg.proto), nodes_owned orelse "local", base_cli_cfg.seed);
    var env_json_buf: [1024]u8 = undefined;
    const env_json = env.toJson(&env_json_buf);

    if (base_cli_cfg.json_output) {
        metrics.printStdout("{{\n  \"scenario\": \"soak\",\n  \"environment\": {s},\n  \"duration_s\": {d:.1},\n  \"interval_s\": {d:.1},\n  \"concurrency\": {d},\n  \"sampling_mode\": \"{s}\",\n  \"overall_sla\": \"{s}\",\n  \"valid\": {s},\n  \"validity_reason\": \"{s}\",\n  \"cumulative_requests\": {d},\n  \"cumulative_errors\": {d},\n  \"overall_error_rate_pct\": {d:.2},\n  \"qps\": {d:.2},\n  \"p50_ms\": {d:.2},\n  \"p90_ms\": {d:.2},\n  \"p99_ms\": {d:.2},\n  \"rss_first_kb\": {d},\n  \"rss_max_kb\": {d},\n  \"rss_growth_pct\": {d:.2},\n  \"fd_first\": {d},\n  \"fd_max\": {d},\n  \"client_samples\": {d},\n  \"client_saturation\": \"{s}\",\n  \"client_cpu_pct_peak\": {d:.1},\n  \"client_softnet_drops\": {d},\n  \"client_retrans_segs\": {d},\n  \"client_rss_kb_peak\": {d},\n  \"client_fds_peak\": {d},\n  \"samples\": [\n", .{
            env_json,
            duration_s,
            interval_s,
            conns,
            sampling_mode,
            verdict,
            if (run_total.valid) "true" else "false",
            run_total.validity_reason,
            run_total.requests,
            run_total.errors,
            run_total.error_rate_pct,
            run_total.qps,
            run_total.p50_ms,
            run_total.p90_ms,
            run_total.p99_ms,
            sampler.first_rss_kb,
            sampler.max_rss_kb,
            rss_growth_pct,
            sampler.first_fds,
            sampler.max_fds,
            sat_monitor.samples,
            saturation.levelName(sat_level),
            sat_monitor.cpu_pct_peak,
            if (sat_monitor.last_drops > (sat_monitor.first_drops orelse 0)) sat_monitor.last_drops - (sat_monitor.first_drops orelse 0) else 0,
            if (sat_monitor.last_retrans > (sat_monitor.first_retrans orelse 0)) sat_monitor.last_retrans - (sat_monitor.first_retrans orelse 0) else 0,
            sat_monitor.rss_kb_peak,
            sat_monitor.fds_peak,
        });
        for (sampler.samples.items, 0..) |s, idx| {
            metrics.printStdout("    {{\n      \"sample\": {d},\n      \"elapsed_s\": {d:.1},\n      \"interval_s\": {d:.1},\n      \"qps\": {d:.2},\n      \"requests\": {d},\n      \"errors\": {d},\n      \"error_rate_pct\": {d:.2},\n      \"p50_ms\": {d:.3},\n      \"p99_ms\": {d:.3},\n      \"rss_kb\": {d},\n      \"open_fds\": {d},\n      \"cpu_pct\": {d:.1}\n    }}{s}\n", .{
                s.sample_idx,
                s.elapsed_s,
                s.interval_s,
                s.qps,
                s.requests,
                s.errors,
                s.error_rate_pct,
                s.p50_ms,
                s.p99_ms,
                s.rss_kb,
                s.open_fds,
                s.cpu_pct,
                if (idx + 1 < sampler.samples.items.len) "," else "",
            });
        }
        metrics.printStdout("  ]\n}}\n", .{});
    } else {
        std.debug.print("\n====================================================================================\n", .{});
        std.debug.print("soak summary\n", .{});
        std.debug.print("====================================================================================\n", .{});
        std.debug.print("Total Duration:        {d:.1}s (sampling: {s})\n", .{ duration_s, sampling_mode });
        std.debug.print("Total Requests:        {d}\n", .{run_total.requests});
        std.debug.print("Total Errors:          {d} ({d:.2}%)\n", .{ run_total.errors, run_total.error_rate_pct });
        std.debug.print("Run QPS:               {d:.2}\n", .{run_total.qps});
        std.debug.print("Run Latency:           P50 {d:.2}ms | P90 {d:.2}ms | P99 {d:.2}ms\n", .{
            run_total.p50_ms,
            run_total.p90_ms,
            run_total.p99_ms,
        });
        std.debug.print("Resource Drift:        RSS {d} KB -> {d} KB (drift {d:.2}%) | FDs {d} -> {d}\n", .{
            sampler.first_rss_kb,
            sampler.max_rss_kb,
            rss_growth_pct,
            sampler.first_fds,
            sampler.max_fds,
        });
        std.debug.print("Interval SLA Failures: {d}/{d}\n", .{ sampler.sla_failures, sampler.samples.items.len });
        std.debug.print("Client Saturation:     {s}\n", .{client_txt});
        std.debug.print("Validity:              {s} ({s})\n", .{
            if (run_total.valid) "valid" else "invalid",
            run_total.validity_reason,
        });
        std.debug.print("Overall SLA Verdict:   {s}\n", .{verdict});
        std.debug.print("Run ID / Build:        {s} / v{s}@{s}\n", .{ env.run_id.slice(), env.version.slice(), env.git_sha.slice() });
        if (ts_sink) |*s| {
            std.debug.print("Timeseries:            {s} ({d} rows, {d} write errors)\n", .{
                base_cli_cfg.timeseries_output.?, s.rows, s.write_errors,
            });
        } else if (dist_timeseries_written) {
            std.debug.print("Timeseries:            {s} ({d} rows, {d} nodes)\n", .{
                base_cli_cfg.timeseries_output.?, dist_timeseries_rows, dist_timeseries_nodes,
            });
        }
        if (base_cli_cfg.server_timeseries_output) |sp| {
            std.debug.print("Server samples:        {s} ({d} rows, failed={})\n", .{
                sp, srv_samples.load(.monotonic), srv_failed.load(.acquire),
            });
        }
        std.debug.print("====================================================================================\n", .{});
    }

    if (base_cli_cfg.artifact_index_output) |index_path| {
        const report = @import("../report/report.zig");
        var coll = report.artifact_index.Collector{};
        if (ts_sink != null or dist_timeseries_written) coll.add("timeseries", base_cli_cfg.timeseries_output);
        if (base_cli_cfg.server_timeseries_output != null and !srv_failed.load(.acquire)) {
            coll.add("server_timeseries", base_cli_cfg.server_timeseries_output);
        }
        const ts_rows: usize = if (ts_sink) |*sink| sink.rows else if (dist_timeseries_written) dist_timeseries_rows else 0;
        report.artifact_index.writeToFile(allocator, index_path, .{
            .run_id = env.run_id.slice(),
            .timestamp = env.timestamp_utc.slice(),
            .version = env.version.slice(),
            .git_sha = env.git_sha.slice(),
            .sut_sha = env.sut_sha.slice(),
            .nodes = env.nodes.slice(),
            .target_url = base_cli_cfg.raw_url,
            .proto = @tagName(base_cli_cfg.proto),
            .duration_s = duration_s,
            .concurrency = conns,
            .workers = run_cfg.threads,
            .valid = run_total.valid,
            .validity_reason = run_total.validity_reason,
            .qps = run_total.qps,
            .p99_ms = run_total.p99_ms,
            .requests_completed = run_total.requests,
            .requests_failed = run_total.errors,
            .status_2xx = run_total.requests -| run_total.errors,
            .errors_total = run_total.errors,
            .timeseries_rows = ts_rows,
            .artifacts = coll.slice(),
        }) catch |err| {
            std.debug.print("warning: artifact index write failed ({s}): {any}\n", .{ index_path, err });
        };
        if (!base_cli_cfg.json_output) std.debug.print("  [\u{2713}] Artifact index exported:        {s}\n", .{index_path});
    }

    if (!all_passed) std.process.exit(3);
}

test "soak: soak sampler converts interval deltas into rate and error percentage" {
    var sampler = Sampler{ .allocator = std.testing.allocator };
    defer sampler.samples.deinit(std.testing.allocator);

    sampler.record(.{
        .elapsed_s = 5.0,
        .interval_s = 2.0,
        .delta_requests = 2000,
        .delta_errors = 10,
        .delta_bytes = 1_000_000,
        .total_requests = 2000,
        .total_errors = 10,
    });

    try std.testing.expectEqual(@as(usize, 1), sampler.samples.items.len);
    const sample = sampler.samples.items[0];
    try std.testing.expectApproxEqAbs(@as(f64, 1000.0), sample.qps, 1e-9);
    try std.testing.expectApproxEqAbs((10.0 / 2010.0) * 100.0, sample.error_rate_pct, 1e-9);
    try std.testing.expectEqual(@as(u64, 2000), sample.requests);
    try std.testing.expectEqual(@as(u64, 10), sample.errors);
}
