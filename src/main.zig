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

    var config = cli.Config.parseArgs(allocator, args) catch |err| {
        if (err == error.MissingUrl or err == error.InvalidArgument or err == error.InvalidProtocol) {
            std.process.exit(1);
        }
        return err;
    };
    defer config.deinit(allocator);
    // 目标主机名 → IPv4 地址（字面量直接复用；主机名走 getaddrinfo）
    var target_ip_owned: ?[]u8 = null;
    defer if (target_ip_owned) |ip| allocator.free(ip);
    if (config.url.host.len > 0) {
        const resolved = cli.resolveHostIpv4(allocator, config.url.host) catch |err| {
            if (err == error.DnsResolutionFailed) {
                std.debug.print("Error: cannot resolve target host '{s}'\n", .{config.url.host});
                std.process.exit(1);
            }
            return err;
        };
        config.target_ip = resolved;
        // DNS 解析返回的是新分配切片，需回收；字面量情形复用 argv 内存
        if (resolved.ptr != config.url.host.ptr) target_ip_owned = @constCast(resolved);
    }
    var effective_config = config;
    effective_config.threads = @min(config.threads, config.connections);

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
        std.debug.print("Threads:        {d} workers\n", .{effective_config.threads});
        std.debug.print("Connections:    {d} total conns\n", .{config.connections});
        std.debug.print("Streams/conn:   {d}\n", .{config.streams});
        std.debug.print("Duration:       {d:.1}s\n", .{config.duration_s});
        if (config.bind_ip) |bip| {
            std.debug.print("Bind IP:        {s}\n", .{bip});
        }
        std.debug.print("Running benchmark for {d:.1}s...\n", .{config.duration_s});
    }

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

    // One common token epoch keeps phased fractional credits aligned across workers.
    const rate_epoch_ns = time.nanoTimestamp();
    for (workers) |w| {
        if (w.metrics.rate_limit_per_worker > 0) w.metrics.rate_last_ns = rate_epoch_ns;
    }
    for (0..effective_config.threads) |i| {
        threads[i] = try std.Thread.spawn(.{}, worker.Worker.run, .{ workers[i], &stop_flag, &measurement_active, &measurement_start_ns, &measurement_end_ns });
    }

    // 主线程监控循环：每 1 秒输出动态看板，直到压测时长到达。
    // Warmup 期间由 worker 自己记录请求 epoch；切换测量期时不跨线程清零统计。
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
    }

    const duration_ns: u64 = @intFromFloat(config.duration_s * 1_000_000_000.0);
    const start_time = time.nanoTimestamp();
    const end_time = start_time + duration_ns;
    measurement_start_ns.store(start_time, .release);
    measurement_end_ns.store(end_time, .release);
    // Workers own counters. Existing requests retain their warmup epoch, and
    // terminals observed after this shared cutoff become aborted-at-stop.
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
        if (!config.json_output) {
            var total_completed: u64 = 0;
            var total_errors: u64 = 0;
            var total_bytes: u64 = 0;
            for (workers) |w| {
                // 跨线程读 Worker 私有计数器：用 acquire 原子读避免撕裂（Worker 单写者，平台对齐 u64 自然原子写）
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

    // 发出停止信号并等待各 Worker 线程退出
    stop_flag.store(true, .release);
    const measured_end = end_time;
    for (threads) |t| {
        t.join();
    }

    // 收集所有 Worker 的度量数据
    var worker_metrics = try allocator.alloc(metrics.WorkerMetrics, effective_config.threads);
    defer allocator.free(worker_metrics);

    for (0..effective_config.threads) |i| {
        worker_metrics[i] = workers[i].metrics;
        workers[i].deinit();
    }

    const measured_duration = @as(f64, @floatFromInt(measured_end - start_time)) / 1_000_000_000.0;
    const agg = metrics.AggregatedMetrics.aggregate(worker_metrics, measured_duration, config.connections, config.streams, config.tolerate_errors);

    if (config.json_output) {
        agg.printJson();
    } else {
        agg.printSummary(config.show_latency);
    }
    if (!agg.valid) std.process.exit(2);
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
