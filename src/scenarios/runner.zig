const std = @import("std");
pub const cli = @import("../cli.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const worker = @import("../engine/worker.zig");
pub const time = @import("../stats/time.zig");
pub const websocket = @import("../engine/websocket.zig");
pub const grpc = @import("../engine/grpc.zig");

/// 执行单次发压工作池，收集 Worker 结果并聚合成 AggregatedMetrics
pub fn runEngine(allocator: std.mem.Allocator, config: cli.Config, quiet: bool) !metrics.AggregatedMetrics {
    if (config.proto == .ws) {
        var wm = metrics.WorkerMetrics{};
        const now = time.nanoTimestamp();
        wm.beginMeasurement(now, now + @as(u64, @intFromFloat(config.duration_s * 1_000_000_000.0)));
        const stop_sig = false;
        try websocket.runWebSocketEngine(allocator, config, &wm, &stop_sig);
        return metrics.AggregatedMetrics.aggregate(&[_]metrics.WorkerMetrics{wm}, config.duration_s, config.connections, 1, config.tolerate_errors);
    } else if (config.proto == .grpc) {
        var wm = metrics.WorkerMetrics{};
        const now = time.nanoTimestamp();
        wm.beginMeasurement(now, now + @as(u64, @intFromFloat(config.duration_s * 1_000_000_000.0)));
        const stop_sig = false;
        try grpc.runGrpcEngine(allocator, config, &wm, &stop_sig);
        return metrics.AggregatedMetrics.aggregate(&[_]metrics.WorkerMetrics{wm}, config.duration_s, config.connections, 1, config.tolerate_errors);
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
