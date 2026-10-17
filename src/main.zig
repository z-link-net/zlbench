const std = @import("std");
pub const cli = @import("cli.zig");
pub const metrics = @import("stats/metrics.zig");
pub const worker = @import("engine/worker.zig");
pub const http1 = @import("engine/http1.zig");
pub const time = @import("stats/time.zig");

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.c_allocator;

    const args = try init.args.toSlice(allocator);
    defer allocator.free(args);

    const config = cli.Config.parseArgs(allocator, args) catch |err| {
        if (err == error.MissingUrl or err == error.InvalidArgument or err == error.InvalidProtocol) {
            std.process.exit(1);
        }
        return err;
    };

    if (!config.json_output) {
        std.debug.print("===================================================================\n", .{});
        std.debug.print("zlbench v0.1.0 - High-Performance Protocol Benchmark (Zig 0.16.0)\n", .{});
        std.debug.print("===================================================================\n", .{});
        std.debug.print("Target:         {s}://{s}:{d}{s}\n", .{
            config.url.scheme,
            config.url.host,
            config.url.port,
            config.url.path,
        });
        std.debug.print("Protocol:       {s}\n", .{@tagName(config.proto)});
        std.debug.print("Threads:        {d} workers\n", .{config.threads});
        std.debug.print("Connections:    {d} total conns\n", .{config.connections});
        std.debug.print("Streams/conn:   {d}\n", .{config.streams});
        std.debug.print("Duration:       {d:.1}s\n", .{config.duration_s});
        if (config.bind_ip) |bip| {
            std.debug.print("Bind IP:        {s}\n", .{bip});
        }
        std.debug.print("Running benchmark for {d:.1}s...\n", .{config.duration_s});
    }

    const conns_per_worker = @max(1, config.connections / config.threads);
    var remainder = config.connections % config.threads;

    var workers = try allocator.alloc(*worker.Worker, config.threads);
    defer allocator.free(workers);
    var threads = try allocator.alloc(std.Thread, config.threads);
    defer allocator.free(threads);

    var stop_flag = std.atomic.Value(bool).init(false);

    for (0..config.threads) |i| {
        const assigned_conns = conns_per_worker + if (remainder > 0) @as(usize, 1) else @as(usize, 0);
        if (remainder > 0) remainder -= 1;

        workers[i] = try worker.Worker.init(allocator, i, assigned_conns, config);
        threads[i] = try std.Thread.spawn(.{}, worker.Worker.run, .{ workers[i], &stop_flag });
    }

    // 主线程监控循环：每 1 秒输出动态看板，直到压测时长到达
    // Warmup：先运行 warmup_s 秒让连接建立与握手稳定，再清零指标正式计时
    if (config.warmup_s > 0.0) {
        if (!config.json_output) {
            std.debug.print("Warmup: running for {d:.1}s (not counted)...\n", .{config.warmup_s});
        }
        const warmup_end_ns = time.nanoTimestamp() + @as(u64, @intFromFloat(config.warmup_s * 1_000_000_000.0));
        while (true) {
            const now = time.nanoTimestamp();
            if (now >= warmup_end_ns) break;
            const rem = warmup_end_ns - now;
            time.sleepNs(@min(1_000_000_000, rem));
        }
        for (workers) |w| {
            w.metrics.resetForWarmup();
        }
    }

    const duration_ns: u64 = @intFromFloat(config.duration_s * 1_000_000_000.0);
    const start_time = time.nanoTimestamp();
    const end_time = start_time + duration_ns;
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
        if (!config.json_output) {
            var total_completed: u64 = 0;
            var total_errors: u64 = 0;
            var total_bytes: u64 = 0;
            for (workers) |w| {
                // 跨线程读 Worker 私有计数器：用 acquire 原子读避免撕裂（Worker 单写者，平台对齐 u64 自然原子写）
                total_completed += @atomicLoad(u64, &w.metrics.requests_completed, .acquire);
                total_errors += @atomicLoad(u64, &w.metrics.errors_connect, .acquire) +
                    @atomicLoad(u64, &w.metrics.errors_timeout, .acquire) +
                    @atomicLoad(u64, &w.metrics.errors_read_write, .acquire);
                total_bytes += @atomicLoad(u64, &w.metrics.bytes_received, .acquire);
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

    // 发出停止信号并等待各 Worker 线程退出
    stop_flag.store(true, .release);
    for (threads) |t| {
        t.join();
    }

    // 收集所有 Worker 的度量数据
    var worker_metrics = try allocator.alloc(metrics.WorkerMetrics, config.threads);
    defer allocator.free(worker_metrics);

    for (0..config.threads) |i| {
        worker_metrics[i] = workers[i].metrics;
        workers[i].deinit();
    }

    const agg = metrics.AggregatedMetrics.aggregate(worker_metrics, config.duration_s, config.connections, config.streams);

    if (config.json_output) {
        agg.printJson();
    } else {
        agg.printSummary(config.show_latency);
    }
}

test {
    _ = @import("cli.zig");
    _ = @import("stats/metrics.zig");
    _ = @import("engine/http1.zig");
    _ = @import("engine/http2.zig");
    _ = @import("engine/worker.zig");
    _ = @import("proto/hpack.zig");
    _ = @import("proto/qpack.zig");
    _ = @import("proto/quic_client_tls.zig");
    _ = @import("engine/http3.zig");
}
