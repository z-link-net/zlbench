//! 通用压测运行器：warmup/measure 阶段、worker 编排与采样。
const std = @import("std");
const signals = @import("../signals.zig");
pub const cli = @import("../cli.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const worker = @import("../engine/worker.zig");
pub const time = @import("../stats/time.zig");
pub const websocket = @import("../engine/websocket.zig");
pub const grpc = @import("../engine/grpc.zig");
pub const proc_sample = @import("../stats/proc_sample.zig");
pub const timeseries = @import("../report/timeseries.zig");
pub const saturation = @import("../stats/saturation.zig");

/// WebSocket/gRPC 多线程 Worker 上下文
/// 每个 Worker 线程运行一个独立的引擎实例，管理自己的连接子集和 epoll
const WsGrpcThreadCtx = struct {
    allocator: std.mem.Allocator,
    cfg: cli.Config,
    assigned_conns: usize,
    wm: metrics.WorkerMetrics,
    stop_flag: std.atomic.Value(bool) = .init(false),

    fn run(self: *WsGrpcThreadCtx) void {
        const now = time.nanoTimestamp();
        self.wm.beginMeasurement(now, now + @as(u64, @intFromFloat(self.cfg.duration_s * 1_000_000_000.0)));
        // 覆盖 cfg.connections 为本线程分配的连接数
        var thread_cfg = self.cfg;
        thread_cfg.connections = self.assigned_conns;
        // 引擎整体失败（TLS/结构性错误）时不能静默归零——打出根因，
        // 否则 run 只会显示 "zero_requests_sent" 之类的笼统原因。
        if (self.cfg.proto == .ws) {
            websocket.runWebSocketEngine(self.allocator, thread_cfg, &self.wm, &self.stop_flag) catch |err| {
                std.debug.print("[ws worker] engine aborted: {s}\n", .{@errorName(err)});
            };
        } else if (self.cfg.proto == .grpc) {
            grpc.runGrpcEngine(self.allocator, thread_cfg, &self.wm, &self.stop_flag) catch |err| {
                std.debug.print("[grpc worker] engine aborted: {s}\n", .{@errorName(err)});
            };
        }
    }
};

/// 单个采样窗口内的进度增量。
/// 数据来源只有 Worker 的原子进度计数器，读取侧无锁、无竞争，
/// 因此可以在压测进行中安全地取区间快照（不像直方图那样有单写者约束）。
pub const ProgressSample = struct {
    /// 相对测量起点的累计秒数
    elapsed_s: f64,
    /// 本窗口实际长度（秒），用于把增量折算成 QPS
    interval_s: f64,
    window_start_ns: u64 = 0,
    window_end_ns: u64 = 0,
    delta_requests: u64,
    delta_errors: u64,
    outcomes: metrics.RequestOutcomes = .{},
    /// 仅在 on_sample 执行期间有效。
    latency_histogram: ?*const metrics.LatencyHistogram = null,
    delta_bytes: u64,
    total_requests: u64,
    total_errors: u64,
    /// 本区间内的延迟分位（来自 Worker 直方图快照差值）。
    /// 0 表示本区间未采集到（无快照 / 第一个区间无基线 / ws-grpc 路径），
    /// 调用方必须把它当作"不可用"，不能拿整轮分位冒充。
    p50_ns: u64 = 0,
    p99_ns: u64 = 0,
    /// 发压机自身的资源占用（/proc 采样，0 = 不可用）
    rss_kb: u64 = 0,
    fds: u64 = 0,
    cpu_pct: f64 = 0,
    /// 内核计数累计值：软中断丢包 / TCP 重传（用于客户端饱和判定）
    softnet_drops: u64 = 0,
    retrans_segs: u64 = 0,

    pub fn saturationSample(self: ProgressSample) saturation.Sample {
        return .{
            .interval_s = self.interval_s,
            .delta_requests = self.delta_requests,
            .cpu_pct = self.cpu_pct,
            .rss_kb = self.rss_kb,
            .fds = self.fds,
            .softnet_drops = self.softnet_drops,
            .retrans_segs = self.retrans_segs,
        };
    }
};

/// 区间采样回调。soak 用它把「每个区间重跑一次引擎」改成
/// 「一次连续长跑 + 区间取样」，连接与 worker 全程常驻。
pub const Phase = enum { scheduled, warming_up, measuring, draining, stopping };

pub const SampleHook = struct {
    ctx: *anyopaque,
    interval_s: f64,
    on_sample: *const fn (ctx: *anyopaque, sample: ProgressSample) void,
    include_histogram: bool = false,
    on_phase: ?*const fn (ctx: *anyopaque, phase: Phase) void = null,
};

fn reportPhase(hook: ?SampleHook, phase: Phase) void {
    if (hook) |h| {
        if (h.on_phase) |callback| callback(h.ctx, phase);
    }
}

/// 区间采样汇：一次 tick 同时完成三件事
///   1) 写时序文件（CSV/JSONL）
///   2) 喂客户端饱和监控（CPU/drop/重传/fd）
///   3) 保留内存副本供 HTML 折线
///
/// 采样是旁路：写盘/判定失败都不影响压测本身。
pub const SampleRecorder = struct {
    allocator: std.mem.Allocator,
    sink: ?*timeseries.Sink = null,
    telemetry: ?*timeseries.Sink = null,
    monitor: ?*saturation.Monitor = null,
    /// 是否保留内存副本（HTML 折线需要；数万行也仅几 MB）
    keep: bool = true,
    include_histogram: bool = false,
    rows: std.ArrayListUnmanaged(timeseries.Row) = .empty,
    /// 内存不足被丢弃的时序行数（旁路采样，绝不影响压测本身）
    dropped_rows: usize = 0,

    pub fn hook(self: *SampleRecorder, interval_s: f64) SampleHook {
        return .{
            .ctx = @ptrCast(self),
            .interval_s = interval_s,
            .on_sample = onSample,
            .include_histogram = self.include_histogram,
            .on_phase = if (self.include_histogram) onPhase else null,
        };
    }

    fn onPhase(ctx: *anyopaque, phase: Phase) void {
        const self: *SampleRecorder = @ptrCast(@alignCast(ctx));
        if (self.sink) |sink| sink.emitPhase(@tagName(phase));
        if (self.telemetry) |sink| sink.emitPhase(@tagName(phase));
    }

    pub fn deinit(self: *SampleRecorder) void {
        if (self.dropped_rows > 0)
            std.debug.print("[sample-recorder] dropped {d} timeline row(s) due to OOM\n", .{self.dropped_rows});
        self.rows.deinit(self.allocator);
    }

    fn onSample(ctx: *anyopaque, s: ProgressSample) void {
        const self: *SampleRecorder = @ptrCast(@alignCast(ctx));
        const row = timeseries.Row{
            .t_s = s.elapsed_s,
            .interval_s = s.interval_s,
            .window_start_ns = s.window_start_ns,
            .window_end_ns = s.window_end_ns,
            .qps = if (s.interval_s > 0)
                @as(f64, @floatFromInt(s.delta_requests)) / s.interval_s
            else
                0,
            .requests = s.delta_requests,
            .errors = s.delta_errors,
            .outcomes = s.outcomes,
            .bytes = s.delta_bytes,
            .p50_ns = s.p50_ns,
            .p99_ns = s.p99_ns,
            .rss_kb = s.rss_kb,
            .fds = s.fds,
            .cpu_pct = s.cpu_pct,
        };
        if (self.sink) |sink| {
            if (s.latency_histogram) |hist| sink.emitHistogram(row, hist) else sink.emit(row);
        }
        if (self.telemetry) |sink| {
            if (s.latency_histogram) |hist| sink.emitHistogram(row, hist) else sink.emit(row);
        }
        if (self.monitor) |m| m.observe(s.saturationSample());
        if (self.keep) self.rows.append(self.allocator, row) catch {
            self.dropped_rows += 1;
        };
    }
};

/// 汇总所有 Worker 的最新快照，折算成本区间的 p50/p99。
///
/// 返回 {0,0} 表示本区间不可用：可能是第一个区间（还没有基线），
/// 也可能是本区间内没有新的完成样本。两种情况都必须如实置 0。
fn intervalPercentiles(
    snapshots: []metrics.HistogramSnapshot,
    prev: *metrics.LatencyHistogram,
    have_prev: *bool,
) [2]u64 {
    const interval = intervalHistogram(snapshots, prev, have_prev, false) orelse return .{ 0, 0 };
    return .{ interval.percentile(50.0), interval.percentile(99.0) };
}

fn intervalHistogram(
    snapshots: []metrics.HistogramSnapshot,
    prev: *metrics.LatencyHistogram,
    have_prev: *bool,
    require_all: bool,
) ?metrics.LatencyHistogram {
    if (snapshots.len == 0) return null;
    var total = metrics.LatencyHistogram{};
    var got = false;
    for (snapshots) |*snap| {
        var one = metrics.LatencyHistogram{};
        if (!snap.read(&one)) {
            if (require_all) return null;
            continue;
        }
        total.merge(&one);
        got = true;
    }
    if (!got) return null;
    // 第一个区间没有上一个快照：用空直方图当基线，差值就是"从测量起点到现在"的分布
    // ——这正好是第一个区间的真实分位，不能因为缺基线就把整段区间丢掉。
    const monotonic = !have_prev.* or !require_all or blk: {
        for (total.buckets, prev.buckets) |current, previous| {
            if (current < previous) break :blk false;
        }
        break :blk true;
    };
    const interval = if (have_prev.*)
        metrics.LatencyHistogram.intervalFrom(&total, prev)
    else
        total;
    prev.* = total;
    have_prev.* = true;
    return if (monotonic) interval else null;
}

test "runner: intervalPercentiles treats the first sample as a full interval" {
    const allocator = std.testing.allocator;
    const snapshots = try allocator.alloc(metrics.HistogramSnapshot, 1);
    defer allocator.free(snapshots);
    snapshots[0] = .{};

    var hist = metrics.LatencyHistogram{};
    hist.record(1_000_000); // 1ms
    snapshots[0].publish(&hist);

    var prev = metrics.LatencyHistogram{};
    var have = false;
    const first = intervalPercentiles(snapshots, &prev, &have);
    try std.testing.expect(first[0] >= 1_000_000);
    try std.testing.expect(first[1] >= 1_000_000);

    // 区间内没有新的完成样本时必须返回 0，不能拿累积分位冒充
    const second = intervalPercentiles(snapshots, &prev, &have);
    try std.testing.expectEqual(@as(u64, 0), second[0]);
    try std.testing.expectEqual(@as(u64, 0), second[1]);

    hist.record(40_000_000); // 40ms
    snapshots[0].publish(&hist);
    const third = intervalPercentiles(snapshots, &prev, &have);
    try std.testing.expect(third[0] >= 30_000_000);
    try std.testing.expect(third[1] >= 30_000_000);
}

/// 执行单次发压工作池，收集 Worker 结果并聚合成 AggregatedMetrics
pub fn runEngine(allocator: std.mem.Allocator, config_in: cli.Config, quiet: bool) !metrics.AggregatedMetrics {
    return runEngineWithHook(allocator, config_in, quiet, null);
}

fn stopRequested(config: cli.Config) bool {
    return signals.requested() or
        (if (config.cancel_requested) |flag| flag.load(.acquire) else false);
}

fn markCancelled(agg: *metrics.AggregatedMetrics) void {
    agg.aborted = true;
    agg.valid = false;
    agg.validity_reason = "cancelled";
}

fn cancelledResult(config: cli.Config) metrics.AggregatedMetrics {
    var agg = metrics.AggregatedMetrics{
        .concurrency = config.connections,
        .streams_per_conn = config.streams,
    };
    markCancelled(&agg);
    return agg;
}

test "runner: cancelled task returns before entering its start barrier" {
    const cancelled = std.atomic.Value(bool).init(true);
    const agg = try runEngine(std.testing.allocator, .{
        .cancel_requested = &cancelled,
        .start_at_ns = time.wallNs() + 180_000_000_000,
    }, true);
    try std.testing.expect(agg.aborted);
    try std.testing.expect(!agg.valid);
    try std.testing.expectEqualStrings("cancelled", agg.validity_reason);
    try std.testing.expectEqual(@as(u64, 0), agg.requests_sent);
}

test "runner: start barrier rejects timestamps beyond its wait budget" {
    try std.testing.expectError(error.StartBarrierTooFar, runEngine(std.testing.allocator, .{
        .start_at_ns = time.wallNs() + 180_000_000_000,
    }, true));
}

fn testRunnerWorkerAllocation(allocator: std.mem.Allocator) !void {
    _ = try runEngine(allocator, .{
        .proto = .h1,
        .connections = 2,
        .threads = 2,
        .duration_s = 0.001,
        .timeout_s = 0.001,
        .target_ip = "127.0.0.1", // allow-hardcoded: 单元测试本地回环地址
        .url = try cli.ParsedUrl.parse("http://127.0.0.1:1/"),
    }, true);
}

test "runner: allocation failure rolls back earlier workers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testRunnerWorkerAllocation, .{});
}

/// 同 runEngine，但允许注入区间采样回调（仅本地多线程 HTTP/H1/H2/H3 路径生效）。
fn windowTimestamp(anchor: u64, elapsed_ns: u64) u64 {
    return if (anchor == 0) 0 else anchor +| elapsed_ns;
}

fn sampleOutcomes(workers: []const *worker.Worker) metrics.RequestOutcomes {
    var sum: metrics.RequestOutcomes = .{};
    for (workers) |w| {
        sum.success +|= w.progress_success.load(.acquire);
        sum.non_2xx +|= w.progress_non_2xx.load(.acquire);
        sum.failed +|= w.progress_failed.load(.acquire);
    }
    return sum;
}

pub fn runEngineWithHook(
    allocator: std.mem.Allocator,
    config_in: cli.Config,
    quiet: bool,
    hook: ?SampleHook,
) !metrics.AggregatedMetrics {
    var config = config_in;
    if (stopRequested(config)) return cancelledResult(config);

    // 未显式指定 --warmup 时自动预热 20% 时长（下限 1s、上限 10s）。
    // 冷启动的 TCP 慢启动 / TLS-QUIC 握手 / 服务端缓存爬坡必须落在预热窗口内，
    // 否则这些一次性成本会被算进延迟分位，短测（10s）可差 20% 以上。
    // 数据面已按 `measured` 标记排除预热期样本，不会破坏计数守恒。
    if (!config.warmup_explicit and config.duration_s >= 2.0) {
        config.warmup_s = @min(@max(config.duration_s * 0.2, 1.0), 10.0);
    }

    // 集群启动栅栏（--start-at-ns，CLOCK_REALTIME）：编排侧逐个 ssh 拉起节点会
    // 造成数秒的启动窗口错位，在 10s 级别的短测里直接导致吞吐量少算。
    // 放在 worker 初始化之前，使各节点的建连与测量窗口都对齐。
    if (config.start_at_ns > 0) {
        const wait_begin = time.wallNs();
        if (wait_begin > 0 and wait_begin < config.start_at_ns) {
            var remaining = config.start_at_ns - wait_begin;
            const max_wait_ns: u64 = 120_000_000_000; // 上限 2min：超出视为配置错误，避免卡死
            if (remaining > max_wait_ns) return error.StartBarrierTooFar;
            reportPhase(hook, .scheduled);
            const wait_deadline_ns = time.nanoTimestamp() +| max_wait_ns;
            while (remaining > 0) {
                if (stopRequested(config)) return cancelledResult(config);
                const now = time.nanoTimestamp();
                if (now >= wait_deadline_ns) return error.StartBarrierTimedOut;
                time.sleepNs(@min(remaining, wait_deadline_ns - now, 50_000_000));
                const now_wall = time.wallNs();
                if (now_wall == 0 or now_wall >= config.start_at_ns) break;
                remaining = config.start_at_ns - now_wall;
            }
        }
        if (!quiet and !config.json_output) {
            std.debug.print("Barrier: aligned start at wall-clock {d} ns\n", .{config.start_at_ns});
        }
    }

    if (stopRequested(config)) return cancelledResult(config);

    if (config.proto == .ws or config.proto == .grpc) {
        return runWsGrpcMultiThreaded(allocator, config, quiet, hook);
    }

    var effective_config = config;
    effective_config.threads = @min(config.threads, config.connections);
    if (effective_config.threads == 0) effective_config.threads = 1;

    const conns_per_worker = config.connections / effective_config.threads;
    var remainder = config.connections % effective_config.threads;

    var workers = try allocator.alloc(*worker.Worker, effective_config.threads);
    defer allocator.free(workers);
    var threads = try allocator.alloc(std.Thread, effective_config.threads);
    defer allocator.free(threads);
    const worker_metrics = try allocator.alloc(metrics.WorkerMetrics, effective_config.threads);
    defer allocator.free(worker_metrics);

    var stop_flag = std.atomic.Value(bool).init(false);
    var measurement_active = std.atomic.Value(bool).init(false);
    var measurement_start_ns = std.atomic.Value(u64).init(0);
    var measurement_end_ns = std.atomic.Value(u64).init(0);

    var initialized: usize = 0;
    defer for (workers[0..initialized]) |w| w.deinit();
    for (0..effective_config.threads) |i| {
        if (stopRequested(config)) return cancelledResult(config);
        const assigned_conns = conns_per_worker + if (remainder > 0) @as(usize, 1) else @as(usize, 0);
        if (remainder > 0) remainder -= 1;

        workers[i] = try worker.Worker.init(allocator, i, assigned_conns, effective_config);
        initialized += 1;
    }

    // P3-2: 只有存在采样回调时才分配直方图快照槽（3 槽 × 12KB × workers）。
    // 没有回调的普通压测路径完全不受影响，`snapshot` 保持 null。
    var snapshots: []metrics.HistogramSnapshot = &.{};
    if (hook != null) {
        snapshots = try allocator.alloc(metrics.HistogramSnapshot, effective_config.threads);
        for (snapshots) |*s| s.* = .{};
    }
    defer if (snapshots.len > 0) allocator.free(snapshots);

    if (snapshots.len > 0) {
        // 发布频率取采样间隔的一半：保证每个采样窗口内至少有一次新快照，
        // 又不至于让 12KB 拷贝变成数据面负担。
        const hook_interval = @max(hook.?.interval_s, 0.4);
        const publish_ns: u64 = if (hook.?.include_histogram) 50_000_000 else @intFromFloat(@max(hook_interval * 0.5, 0.1) * 1_000_000_000.0);
        for (workers, 0..) |w, i| {
            w.snapshot = &snapshots[i];
            w.snapshot_interval_ns = publish_ns;
        }
    }

    const rate_epoch_ns = time.nanoTimestamp();
    for (workers) |w| {
        if (w.metrics.rate_limit_per_worker > 0) w.metrics.rate_last_ns = rate_epoch_ns;
    }
    if (stopRequested(config)) return cancelledResult(config);
    {
        var started: usize = 0;
        errdefer {
            stop_flag.store(true, .release);
            for (threads[0..started]) |thread| thread.join();
        }
        for (0..effective_config.threads) |i| {
            threads[i] = try std.Thread.spawn(.{}, worker.Worker.run, .{ workers[i], &stop_flag, &measurement_active, &measurement_start_ns, &measurement_end_ns });
            started += 1;
        }
    }

    // 预热
    if (config.warmup_s > 0.0) {
        reportPhase(hook, .warming_up);
        if (!quiet and !config.json_output) {
            std.debug.print("Warmup: running for {d:.1}s (not counted)...\n", .{config.warmup_s});
        }
        const warmup_end_ns = time.nanoTimestamp() + @as(u64, @intFromFloat(config.warmup_s * 1_000_000_000.0));
        while (!stopRequested(config)) {
            const now = time.nanoTimestamp();
            if (now >= warmup_end_ns) break;
            const rem = warmup_end_ns - now;
            time.sleepNs(@min(50_000_000, rem));
        }
    }

    if (stopRequested(config)) {
        reportPhase(hook, .stopping);
        stop_flag.store(true, .release);
        for (threads) |thread| thread.join();
        return cancelledResult(config);
    }

    const duration_ns: u64 = @intFromFloat(config.duration_s * 1_000_000_000.0);
    const start_time = time.nanoTimestamp();
    const measurement_wall_ns = time.wallNs();
    const end_time = start_time + duration_ns;
    measurement_start_ns.store(start_time, .release);
    measurement_end_ns.store(end_time, .release);
    measurement_active.store(true, .release);
    reportPhase(hook, .measuring);

    // 监控循环：一个 tick 同时服务三件事
    //  1) 进度打印（≥1s 一次，避免长稳跑刷屏抢占 IO 线程 CPU）
    //  2) 区间采样回调（soak 用，区间边界由 hook.interval_s 决定）
    //  3) 结束判定
    // tick 取 200ms：区间采样误差上界 200ms，对 5s~60s 的区间可忽略。
    var measured_end = end_time;
    var aborted = false;
    var last_print_ns = start_time;
    var last_print_completed: u64 = 0;
    var last_print_bytes: u64 = 0;

    var sample_last_ns = start_time;
    var sample_last_completed: u64 = 0;
    var sample_last_errors: u64 = 0;
    var sample_last_outcomes: metrics.RequestOutcomes = .{};
    var sample_last_bytes: u64 = 0;
    var snap_prev = metrics.LatencyHistogram{};
    var have_snapshot = false;
    var histogram_window_valid = true;
    var proc_sampler = proc_sample.Sampler.init();
    const sample_interval_ns: u64 = if (hook) |h|
        @intFromFloat(@max(h.interval_s, 0.2) * 1_000_000_000.0)
    else
        0;
    var next_sample_ns = start_time +| sample_interval_ns;

    while (true) {
        const now = time.nanoTimestamp();
        if (now >= end_time) break;

        if (stopRequested(config)) {
            aborted = true;
            measured_end = now;
            // worker 在此时刻停止派发，并排空已在途的请求。
            measurement_end_ns.store(measured_end, .release);
            break;
        }

        const poll_interval_ns: u64 = if (config.cancel_requested != null) 50_000_000 else 200_000_000;
        const next_wakeup = if (sample_interval_ns > 0) @min(end_time, next_sample_ns) else end_time;
        time.sleepNs(@min(poll_interval_ns, next_wakeup -| now));

        const current_time = time.nanoTimestamp();
        var total_completed: u64 = 0;
        var total_errors: u64 = 0;
        var total_bytes: u64 = 0;
        for (workers) |w| {
            total_completed += w.progress_completed.load(.acquire);
            total_errors += w.progress_errors.load(.acquire);
            total_bytes += w.progress_bytes.load(.acquire);
        }

        if (!quiet and !config.json_output and current_time - last_print_ns >= 1_000_000_000) {
            const elapsed_s = @as(f64, @floatFromInt(current_time - start_time)) / 1_000_000_000.0;
            const interval_s = @as(f64, @floatFromInt(current_time - last_print_ns)) / 1_000_000_000.0;
            const delta_reqs = total_completed -| last_print_completed;
            const delta_bytes = total_bytes -| last_print_bytes;
            const inst_qps = if (interval_s > 0)
                @as(f64, @floatFromInt(delta_reqs)) / interval_s
            else
                0;
            const mb_s = if (interval_s > 0)
                (@as(f64, @floatFromInt(delta_bytes)) / (1024.0 * 1024.0)) / interval_s
            else
                0;

            last_print_ns = current_time;
            last_print_completed = total_completed;
            last_print_bytes = total_bytes;

            std.debug.print("  [{d:>5.1}s / {d:.1}s] QPS: {d:>8.1} | Rate: {d:>6.2} MB/s | Reqs: {d:>8} | Errs: {d}\n", .{
                elapsed_s,
                config.duration_s,
                inst_qps,
                mb_s,
                total_completed,
                total_errors,
            });
        }

        if (hook) |h| {
            if (sample_interval_ns > 0 and current_time >= next_sample_ns) {
                const interval_s = @as(f64, @floatFromInt(current_time - sample_last_ns)) / 1_000_000_000.0;
                const histogram = intervalHistogram(snapshots, &snap_prev, &have_snapshot, h.include_histogram);
                const wire_histogram = if (h.include_histogram and histogram_window_valid and histogram != null) &histogram.? else null;
                histogram_window_valid = histogram != null;
                const proc = proc_sampler.sample(interval_s);
                const outcomes = sampleOutcomes(workers);
                h.on_sample(h.ctx, .{
                    .elapsed_s = @as(f64, @floatFromInt(current_time - start_time)) / 1_000_000_000.0,
                    .interval_s = interval_s,
                    .window_start_ns = windowTimestamp(measurement_wall_ns, sample_last_ns - start_time),
                    .window_end_ns = windowTimestamp(measurement_wall_ns, current_time - start_time),
                    .delta_requests = total_completed -| sample_last_completed,
                    .delta_errors = total_errors -| sample_last_errors,
                    .outcomes = outcomes.delta(sample_last_outcomes),
                    .delta_bytes = total_bytes -| sample_last_bytes,
                    .total_requests = total_completed,
                    .total_errors = total_errors,
                    .p50_ns = if (histogram) |*hist| hist.percentile(50.0) else 0,
                    .p99_ns = if (histogram) |*hist| hist.percentile(99.0) else 0,
                    .latency_histogram = wire_histogram,
                    .rss_kb = proc.rss_kb,
                    .fds = proc.fds,
                    .cpu_pct = proc.cpu_pct,
                    .softnet_drops = proc.softnet_drops,
                    .retrans_segs = proc.retrans_segs,
                });
                sample_last_ns = current_time;
                next_sample_ns = current_time +| (sample_interval_ns - (current_time - start_time) % sample_interval_ns);
                sample_last_completed = total_completed;
                sample_last_errors = total_errors;
                sample_last_outcomes = outcomes;
                sample_last_bytes = total_bytes;
            }
        }
    }

    // 补发尾段：tick 粒度会让最后一个区间短于 interval_s（8s/2s 只会出 3 条），
    // 不补发就系统性丢掉尾段负载。残段短于 200ms 时丢弃，避免刷出 QPS=0 的空样本。
    if (hook) |h| {
        if (sample_interval_ns > 0) {
            const current_time = @min(time.nanoTimestamp(), measured_end);
            if (current_time > sample_last_ns and current_time - sample_last_ns >= 200_000_000) {
                var tail_completed: u64 = 0;
                var tail_errors: u64 = 0;
                var tail_bytes: u64 = 0;
                for (workers) |w| {
                    tail_completed += w.progress_completed.load(.acquire);
                    tail_errors += w.progress_errors.load(.acquire);
                    tail_bytes += w.progress_bytes.load(.acquire);
                }
                const tail_interval_s = @as(f64, @floatFromInt(current_time - sample_last_ns)) / 1_000_000_000.0;
                const histogram = intervalHistogram(snapshots, &snap_prev, &have_snapshot, h.include_histogram);
                const tail_proc = proc_sampler.sample(tail_interval_s);
                h.on_sample(h.ctx, .{
                    .elapsed_s = @as(f64, @floatFromInt(current_time - start_time)) / 1_000_000_000.0,
                    .interval_s = tail_interval_s,
                    .window_start_ns = windowTimestamp(measurement_wall_ns, sample_last_ns - start_time),
                    .window_end_ns = windowTimestamp(measurement_wall_ns, current_time - start_time),
                    .delta_requests = tail_completed -| sample_last_completed,
                    .delta_errors = tail_errors -| sample_last_errors,
                    .outcomes = sampleOutcomes(workers).delta(sample_last_outcomes),
                    .delta_bytes = tail_bytes -| sample_last_bytes,
                    .total_requests = tail_completed,
                    .total_errors = tail_errors,
                    .p50_ns = if (histogram) |*hist| hist.percentile(50.0) else 0,
                    .p99_ns = if (histogram) |*hist| hist.percentile(99.0) else 0,
                    .latency_histogram = if (h.include_histogram and histogram_window_valid and histogram != null) &histogram.? else null,
                    .rss_kb = tail_proc.rss_kb,
                    .fds = tail_proc.fds,
                    .cpu_pct = tail_proc.cpu_pct,
                    .softnet_drops = tail_proc.softnet_drops,
                    .retrans_segs = tail_proc.retrans_segs,
                });
            }
        }
    }

    reportPhase(hook, if (aborted or stopRequested(config)) .stopping else .draining);
    for (threads) |t| {
        t.join();
    }

    for (0..effective_config.threads) |i| {
        worker_metrics[i] = workers[i].metrics;
    }

    const measured_duration = @as(f64, @floatFromInt(measured_end - start_time)) / 1_000_000_000.0;
    var agg = metrics.AggregatedMetrics.aggregate(worker_metrics, measured_duration, config.connections, config.streams, config.tolerate_errors);
    agg.target_rate_qps = config.rate_limit;
    if (measurement_wall_ns != 0) {
        agg.measurement_start_unix_ns = measurement_wall_ns;
        agg.measurement_end_unix_ns = measurement_wall_ns +| (measured_end - start_time);
    }
    agg.generator.available_cpu_count = @import("../stats/affinity.zig").availableCount();
    if (config.collect_worker_affinity) {
        const cpu_ids = try allocator.alloc(?u16, workers.len);
        for (workers, cpu_ids) |w, *id| id.* = w.pinned_cpu;
        agg.worker_cpu_ids = cpu_ids;
        agg.generator.binary_sha256 = @import("../stats/environ.zig").executableSha256();
    }
    agg.drain_duration_s = @as(f64, @floatFromInt(time.nanoTimestamp() - measured_end)) / 1_000_000_000.0;
    if (aborted or stopRequested(config)) markCancelled(&agg);
    return agg;
}

/// WebSocket/gRPC 多线程 Worker 池执行器
///
/// 将 `config.connections` 按 `config.threads` 分配到多个 Worker 线程，每个线程
/// 运行独立的 `runWebSocketEngine`/`runGrpcEngine` 实例（独立 epoll + 连接子集），
/// 最后聚合各线程的 WorkerMetrics。
///
/// 这解决了原单 Worker 路径在高并发下的瓶颈：单线程 epoll 无法利用多核，
/// 且单线程的连接管理（TLS 握手、帧解析）成为吞吐量上限。
fn runWsGrpcMultiThreaded(allocator: std.mem.Allocator, config: cli.Config, quiet: bool, hook: ?SampleHook) !metrics.AggregatedMetrics {
    const num_threads = blk: {
        const t = @min(config.threads, config.connections);
        break :blk if (t == 0) 1 else t;
    };

    const conns_per_thread = config.connections / num_threads;
    var remainder = config.connections % num_threads;

    var contexts = try allocator.alloc(WsGrpcThreadCtx, num_threads);
    defer allocator.free(contexts);
    var threads = try allocator.alloc(std.Thread, num_threads);
    defer allocator.free(threads);
    const worker_metrics = try allocator.alloc(metrics.WorkerMetrics, num_threads);
    defer allocator.free(worker_metrics);

    for (0..num_threads) |i| {
        const assigned = conns_per_thread + if (remainder > 0) @as(usize, 1) else @as(usize, 0);
        if (remainder > 0) remainder -= 1;
        contexts[i] = .{
            .allocator = allocator,
            .cfg = config,
            .assigned_conns = assigned,
            .wm = metrics.WorkerMetrics{},
        };
    }

    {
        var started: usize = 0;
        errdefer {
            for (contexts[0..started]) |*ctx| ctx.stop_flag.store(true, .release);
            for (threads[0..started]) |thread| thread.join();
        }
        for (0..num_threads) |i| {
            threads[i] = try std.Thread.spawn(.{}, WsGrpcThreadCtx.run, .{&contexts[i]});
            started += 1;
        }
    }

    // 等待测量结束（与 HTTP 路径一致的计时逻辑）
    const duration_ns: u64 = @intFromFloat(config.duration_s * 1_000_000_000.0);
    const start_time = time.nanoTimestamp();
    reportPhase(hook, .measuring);
    if (!quiet and !config.json_output) {
        std.debug.print("Running {s} benchmark for {d:.1}s with {d} threads x {d} conns...\n", .{
            @tagName(config.proto),
            config.duration_s,
            num_threads,
            conns_per_thread,
        });
    }
    const end_target_ns = start_time + duration_ns;
    while (!stopRequested(config)) {
        const now = time.nanoTimestamp();
        if (now >= end_target_ns) break;
        const remain = end_target_ns - now;
        const chunk: u64 = @min(remain, 50_000_000); // 50ms 轮询粒度，确保 Ctrl+C 能够即时中断退出
        time.sleepNs(chunk);
    }
    const measured_end = time.nanoTimestamp();

    // 通知所有线程停止
    reportPhase(hook, if (stopRequested(config)) .stopping else .draining);
    for (contexts) |*ctx| ctx.stop_flag.store(true, .release);
    for (threads) |t| t.join();

    // 聚合各线程的 WorkerMetrics
    for (0..num_threads) |i| {
        worker_metrics[i] = contexts[i].wm;
    }

    const measured_duration = @as(f64, @floatFromInt(measured_end - start_time)) / 1_000_000_000.0;
    var agg = metrics.AggregatedMetrics.aggregate(worker_metrics, measured_duration, config.connections, 1, config.tolerate_errors);
    if (stopRequested(config)) markCancelled(&agg);
    return agg;
}
