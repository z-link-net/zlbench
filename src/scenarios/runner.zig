const std = @import("std");
pub const cli = @import("../cli.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const worker = @import("../engine/worker.zig");
pub const time = @import("../stats/time.zig");
pub const websocket = @import("../engine/websocket.zig");
pub const grpc = @import("../engine/grpc.zig");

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
        if (self.cfg.proto == .ws) {
            websocket.runWebSocketEngine(self.allocator, thread_cfg, &self.wm, &self.stop_flag) catch {};
        } else if (self.cfg.proto == .grpc) {
            grpc.runGrpcEngine(self.allocator, thread_cfg, &self.wm, &self.stop_flag) catch {};
        }
    }
};

/// 执行单次发压工作池，收集 Worker 结果并聚合成 AggregatedMetrics
pub fn runEngine(allocator: std.mem.Allocator, config: cli.Config, quiet: bool) !metrics.AggregatedMetrics {
    if (config.proto == .ws or config.proto == .grpc) {
        return runWsGrpcMultiThreaded(allocator, config, quiet);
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

    var stop_flag = std.atomic.Value(bool).init(false);
    var measurement_active = std.atomic.Value(bool).init(false);
    var measurement_start_ns = std.atomic.Value(u64).init(0);
    var measurement_end_ns = std.atomic.Value(u64).init(0);

    for (0..effective_config.threads) |i| {
        const assigned_conns = conns_per_worker + if (remainder > 0) @as(usize, 1) else @as(usize, 0);
        if (remainder > 0) remainder -= 1;

        workers[i] = try worker.Worker.init(allocator, i, assigned_conns, effective_config);
    }

    const rate_epoch_ns = time.nanoTimestamp();
    for (workers) |w| {
        if (w.metrics.rate_limit_per_worker > 0) w.metrics.rate_last_ns = rate_epoch_ns;
    }
    for (0..effective_config.threads) |i| {
        threads[i] = try std.Thread.spawn(.{}, worker.Worker.run, .{ workers[i], &stop_flag, &measurement_active, &measurement_start_ns, &measurement_end_ns });
    }

    // Warmup
    if (config.warmup_s > 0.0) {
        if (!quiet and !config.json_output) {
            std.debug.print("Warmup: running for {d:.1}s (not counted)...\n", .{config.warmup_s});
        }
        const warmup_end_ns = time.nanoTimestamp() + @as(u64, @intFromFloat(config.warmup_s * 1_000_000_000.0));
        while (true) {
            const now = time.nanoTimestamp();
            if (now >= warmup_end_ns) break;
            const rem = warmup_end_ns - now;
            time.sleepNs(@min(1_000_000_000, rem));
        }
    }

    const duration_ns: u64 = @intFromFloat(config.duration_s * 1_000_000_000.0);
    const start_time = time.nanoTimestamp();
    const end_time = start_time + duration_ns;
    measurement_start_ns.store(start_time, .release);
    measurement_end_ns.store(end_time, .release);
    measurement_active.store(true, .release);

    var last_time = start_time;
    var last_completed: u64 = 0;
    var last_bytes: u64 = 0;

    while (true) {
        const now = time.nanoTimestamp();
        if (now >= end_time) break;

        const remaining_ns = end_time - now;
        const sleep_step_ns = @min(1_000_000_000, remaining_ns);
        time.sleepNs(sleep_step_ns);

        const current_time = time.nanoTimestamp();
        if (!quiet and !config.json_output) {
            var total_completed: u64 = 0;
            var total_errors: u64 = 0;
            var total_bytes: u64 = 0;
            for (workers) |w| {
                total_completed += w.progress_completed.load(.acquire);
                total_errors += w.progress_errors.load(.acquire);
                total_bytes += w.progress_bytes.load(.acquire);
            }

            const elapsed_s = @as(f64, @floatFromInt(current_time - start_time)) / 1_000_000_000.0;
            const interval_s = @as(f64, @floatFromInt(current_time - last_time)) / 1_000_000_000.0;
            const delta_reqs = if (total_completed >= last_completed) total_completed - last_completed else 0;
            const delta_bytes = if (total_bytes >= last_bytes) total_bytes - last_bytes else 0;
            const inst_qps = if (interval_s > 0) @as(f64, @floatFromInt(delta_reqs)) / interval_s else 0;
            const mb_s = if (interval_s > 0) (@as(f64, @floatFromInt(delta_bytes)) / (1024.0 * 1024.0)) / interval_s else 0;

            last_time = current_time;
            last_completed = total_completed;
            last_bytes = total_bytes;

            std.debug.print("  [{d:>5.1}s / {d:.1}s] QPS: {d:>8.1} | Rate: {d:>6.2} MB/s | Reqs: {d:>8} | Errs: {d}\n", .{
                elapsed_s,
                config.duration_s,
                inst_qps,
                mb_s,
                total_completed,
                total_errors,
            });
        }
    }

    stop_flag.store(true, .release);
    const measured_end = end_time;
    for (threads) |t| {
        t.join();
    }

    var worker_metrics = try allocator.alloc(metrics.WorkerMetrics, effective_config.threads);
    defer allocator.free(worker_metrics);

    for (0..effective_config.threads) |i| {
        worker_metrics[i] = workers[i].metrics;
        workers[i].deinit();
    }

    const measured_duration = @as(f64, @floatFromInt(measured_end - start_time)) / 1_000_000_000.0;
    return metrics.AggregatedMetrics.aggregate(worker_metrics, measured_duration, config.connections, config.streams, config.tolerate_errors);
}

/// WebSocket/gRPC 多线程 Worker 池执行器
///
/// 将 `config.connections` 按 `config.threads` 分配到多个 Worker 线程，每个线程
/// 运行独立的 `runWebSocketEngine`/`runGrpcEngine` 实例（独立 epoll + 连接子集），
/// 最后聚合各线程的 WorkerMetrics。
///
/// 这解决了原单 Worker 路径在高并发下的瓶颈：单线程 epoll 无法利用多核，
/// 且单线程的连接管理（TLS 握手、帧解析）成为吞吐量上限。
fn runWsGrpcMultiThreaded(allocator: std.mem.Allocator, config: cli.Config, quiet: bool) !metrics.AggregatedMetrics {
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

    // 启动所有线程
    for (0..num_threads) |i| {
        threads[i] = try std.Thread.spawn(.{}, WsGrpcThreadCtx.run, .{&contexts[i]});
    }

    // 等待测量结束（与 HTTP 路径一致的计时逻辑）
    const duration_ns: u64 = @intFromFloat(config.duration_s * 1_000_000_000.0);
    const start_time = time.nanoTimestamp();
    if (!quiet and !config.json_output) {
        std.debug.print("Running {s} benchmark for {d:.1}s with {d} threads x {d} conns...\n", .{
            @tagName(config.proto),
            config.duration_s,
            num_threads,
            conns_per_thread,
        });
    }
    time.sleepNs(duration_ns);
    const measured_end = time.nanoTimestamp();

    // 通知所有线程停止
    for (contexts) |*ctx| ctx.stop_flag.store(true, .release);
    for (threads) |t| t.join();

    // 聚合各线程的 WorkerMetrics
    var worker_metrics = try allocator.alloc(metrics.WorkerMetrics, num_threads);
    defer allocator.free(worker_metrics);
    for (0..num_threads) |i| {
        worker_metrics[i] = contexts[i].wm;
    }

    const measured_duration = @as(f64, @floatFromInt(measured_end - start_time)) / 1_000_000_000.0;
    return metrics.AggregatedMetrics.aggregate(worker_metrics, measured_duration, config.connections, 1, config.tolerate_errors);
}
