//! zlbench 可执行入口：子命令分派与模块装配。
const std = @import("std");
pub const cli = @import("cli.zig");
pub const metrics = @import("stats/metrics.zig");
pub const worker = @import("engine/worker.zig");
pub const http1 = @import("engine/http1.zig");
pub const time = @import("stats/time.zig");
pub const config_mod = @import("config/config.zig");
pub const runner = @import("scenarios/runner.zig");
pub const ladder = @import("scenarios/ladder.zig");
pub const soak = @import("scenarios/soak.zig");
pub const baseline = @import("scenarios/baseline.zig");
pub const cluster = @import("orchestrator/cluster.zig");
pub const doctor = @import("doctor/doctor.zig");
pub const capacity = @import("scenarios/capacity.zig");
pub const chaos = @import("scenarios/chaos.zig");
pub const report = @import("report/report.zig");
pub const adaptive = @import("scenarios/adaptive.zig");
const lib = @import("lib.zig");
pub const signals = @import("signals.zig");
const build_options = @import("build_options");
const ZLBENCH_VERSION = build_options.version;
pub const template = @import("scenarios/template.zig");
pub const environ = @import("stats/environ.zig");
pub const timeseries = @import("report/timeseries.zig");
pub const dist_timeseries = @import("orchestrator/dist_timeseries.zig");
pub const saturation = @import("stats/saturation.zig");
pub const transaction = @import("scenarios/transaction.zig");
const posix_c = @import("engine/csys.zig").c;

/// 场景入口统一的目标地址双栈解析：
/// 尊重 --prefer-ipv6，不再强制回落 IPv4；结果写回 config（owned 生命周期由 config.deinit 管理）
fn resolveTargetDual(allocator: std.mem.Allocator, config: *cli.Config) !void {
    if (config.url.host.len == 0) return;
    // 若在 parseArgs 阶段已成功解析目标 IP，直接复用，避免每次重复发起 DNS 网络查询
    if (config.target_ip_owned != null) return;

    if (config.dns_resolver == .zlstack) {
        const res = cli.resolveHostZlstackDual(allocator, config.url.host, config.prefer_ipv6) catch |err| {
            std.debug.print("Error: cannot resolve target host '{s}' via zlstack DNS: {any}\n", .{ config.url.host, err });
            std.process.exit(1);
        };
        if (config.target_ip_owned) |old| allocator.free(old);
        config.target_ip = res.ip;
        config.target_ip_owned = res.ip;
        config.is_ipv6 = res.family == .ipv6;
        return;
    }

    const res = cli.resolveHostDual(allocator, config.url.host, config.prefer_ipv6) catch |err| {
        if (err == error.DnsResolutionFailed) {
            std.debug.print("Error: cannot resolve target host '{s}'\n", .{config.url.host});
            std.process.exit(1);
        }
        return err;
    };
    if (config.target_ip_owned) |old| allocator.free(old);
    config.target_ip = res.ip;
    config.target_ip_owned = res.ip;
    config.is_ipv6 = res.family == .ipv6;
}

/// 忽略 SIGPIPE，让「对端已消失后继续写」回到可处理的错误路径。
///
/// 压测器必须在服务端 RST/EOF 后继续跑完剩余连接：默认 SIGPIPE 处置会直接打死
/// 整个进程，本轮所有采样与错误计数一并丢失（`--h1 https` 打真实服务端可复现）。
/// 忽略后 write()/SSL_write() 返回 -1/EPIPE，engine 既有的 `w <= 0` 分支会记
/// recordReadWriteErrorAt 并退避重连，语义与其它连接错误完全一致。
fn ignoreSigPipe() void {
    var sa = std.c.Sigaction{
        // SIG_IGN 在 ABI 上就是整数值 1 的"假"函数指针
        .handler = .{ .handler = @ptrFromInt(1) },
        .mask = std.mem.zeroes(std.c.sigset_t),
        .flags = 0,
    };
    _ = std.c.sigaction(std.c.SIG.PIPE, &sa, null);
}

/// 裁剪构建里访问被关闭的子命令时给出明确失败，而不是静默退回其它子命令。
fn featureDisabled(comptime name: []const u8, comptime subcommand: []const u8) noreturn {
    std.debug.print("Error: this build was compiled without {s} support (-D{s}=false); subcommand '{s}' is unavailable\n", .{ name, name, subcommand });
    std.process.exit(1);
}

pub fn main(init: std.process.Init.Minimal) !void {
    // 必须在任何套接字写之前生效，故置于入口第一行
    ignoreSigPipe();
    // SIGINT/SIGTERM -> 原子置位，场景循环在 tick 点提前收尾并输出部分报表
    signals.install();
    @import("orchestrator/remote_exec.zig").controller_environ = init.environ;
    const allocator = std.heap.c_allocator;

    const args = try init.args.toSlice(allocator);
    defer allocator.free(args);

    var config = cli.Config.parseArgs(allocator, args) catch |err| {
        if (err == error.MissingUrl or err == error.InvalidArgument or err == error.InvalidProtocol or err == error.InvalidGlobalRate) {
            std.process.exit(1);
        }
        return err;
    };
    defer config.deinit(allocator);

    switch (config.subcommand) {
        .help => return,
        .version => {
            // 机器可读输出走 stdout（metrics.writeStdout 约定）：远端构建一致性门用
            // `ssh ... version --json` 捕获 stdout，写 stderr 会探测不到 sha 而整场分发失败。
            for (config.sub_args) |a| {
                if (std.mem.eql(u8, a, "--json")) {
                    metrics.printStdout("{{\"version\":\"{s}\",\"git_sha\":\"{s}\",\"ssh_live_telemetry\":1,\"wall_clock_ns\":{d}}}\n", .{
                        ZLBENCH_VERSION, build_options.git_sha, time.wallNs(),
                    });
                    return;
                }
            }
            metrics.printStdout("zlbench v{s}\n", .{ZLBENCH_VERSION});
            return;
        },
        .init => {
            var out_path: []const u8 = "zlbench.toml";
            var force = false;
            var i: usize = 0;
            while (i < config.sub_args.len) : (i += 1) {
                if (std.mem.eql(u8, config.sub_args[i], "-o") or std.mem.eql(u8, config.sub_args[i], "--output")) {
                    i += 1;
                    if (i < config.sub_args.len) out_path = config.sub_args[i];
                } else if (std.mem.eql(u8, config.sub_args[i], "-f") or std.mem.eql(u8, config.sub_args[i], "--force")) {
                    force = true;
                }
            }
            const io = std.Io.Threaded.global_single_threaded.io();
            if (!force) {
                if (std.Io.Dir.cwd().statFile(io, out_path, .{})) |_| {
                    std.debug.print("Error: '{s}' already exists. Use -f or --force to overwrite.\n", .{out_path});
                    std.process.exit(1);
                } else |_| {}
            }
            std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = config_mod.ZlbenchConfig.template() }) catch |err| {
                std.debug.print("Error: cannot write template file '{s}': {}\n", .{ out_path, err });
                std.process.exit(1);
            };
            std.debug.print("[✓] Generated '{s}' configuration template successfully.\n", .{out_path});
            return;
        },
        .baseline => {
            var zl_cfg = try config_mod.ZlbenchConfig.loadDefaultOrFile(allocator, config.config_file);
            defer zl_cfg.deinit();
            try baseline.runBaseline(allocator, zl_cfg, config.sub_args);
            return;
        },
        .cluster => {
            if (comptime build_options.orchestrator) {
                var zl_cfg = try config_mod.ZlbenchConfig.loadDefaultOrFile(allocator, config.config_file);
                defer zl_cfg.deinit();

                if (config.sub_args.len == 0 or std.mem.eql(u8, config.sub_args[0], "status") or std.mem.eql(u8, config.sub_args[0], "ping")) {
                    try lib.orchestrator.runClusterStatus(allocator, zl_cfg);
                    return;
                } else if (std.mem.eql(u8, config.sub_args[0], "deploy") or std.mem.eql(u8, config.sub_args[0], "sync")) {
                    const local_bin = if (config.sub_args.len > 1) config.sub_args[1] else null;
                    try lib.orchestrator.runClusterDeploy(allocator, zl_cfg, local_bin);
                    return;
                } else if (std.mem.eql(u8, config.sub_args[0], "info")) {
                    const endpoints = try zl_cfg.cluster.getEndpoints(allocator);
                    defer allocator.free(endpoints);
                    std.debug.print("Cluster Controller Bind IP: {s}\n", .{zl_cfg.cluster.bind_ip orelse "0.0.0.0"}); // allow-hardcoded: 未配置时的显示兜底
                    std.debug.print("Configured Cluster Endpoints ({d} total):\n", .{endpoints.len});
                    for (endpoints, 0..) |ep, idx| {
                        std.debug.print("  [{d}] Host: {s:<15} | Bind IP: {s}\n", .{ idx + 1, ep.ssh_host, ep.bind_ip });
                    }
                    return;
                } else {
                    cli.Config.printClusterHelp();
                    return;
                }
            } else {
                featureDisabled("orchestrator", "cluster");
            }
        },
        .doctor => {
            var zl_cfg = try config_mod.ZlbenchConfig.loadDefaultOrFile(allocator, config.config_file);
            defer zl_cfg.deinit();
            try doctor.runDoctor(allocator, zl_cfg, config.iface, config.json_output, config.distributed);
            return;
        },
        .capacity => {
            try resolveTargetDual(allocator, &config);
            var zl_cfg = try config_mod.ZlbenchConfig.loadDefaultOrFile(allocator, config.config_file);
            defer zl_cfg.deinit();

            var modes_buf: [3]u8 = undefined;
            var modes_len: usize = 0;
            if (std.ascii.eqlIgnoreCase(config.scenario_mode, "a") or std.ascii.eqlIgnoreCase(config.scenario_mode, "idle")) {
                modes_buf[0] = 'A';
                modes_len = 1;
            } else if (std.ascii.eqlIgnoreCase(config.scenario_mode, "b") or std.ascii.eqlIgnoreCase(config.scenario_mode, "heartbeat") or std.ascii.eqlIgnoreCase(config.scenario_mode, "keepalive")) {
                modes_buf[0] = 'B';
                modes_len = 1;
            } else if (std.ascii.eqlIgnoreCase(config.scenario_mode, "c") or std.ascii.eqlIgnoreCase(config.scenario_mode, "saturation")) {
                modes_buf[0] = 'C';
                modes_len = 1;
            } else {
                modes_buf[0] = 'A';
                modes_buf[1] = 'B';
                modes_len = 2;
            }

            var results_list: std.ArrayListUnmanaged(capacity.CapacityResult) = .empty;
            defer results_list.deinit(allocator);

            for (modes_buf[0..modes_len]) |m| {
                if (config.distributed) {
                    const r = try capacity.runDistributedCapacity(allocator, zl_cfg, config, m);
                    try results_list.append(allocator, r);
                } else {
                    const r = try capacity.runLocalCapacity(
                        allocator,
                        config.url,
                        config.target_ip,
                        config.connections,
                        config.duration_s,
                        config.interval_s orelse 5.0,
                        config.bind_ip,
                        m,
                        config.url.is_tls,
                        config.verify_tls,
                    );
                    try results_list.append(allocator, r);
                }
            }

            if (config.json_output) {
                try capacity.printCapacityJson(results_list.items);
            } else {
                capacity.printCapacityReport(results_list.items);
            }

            for (results_list.items) |r| {
                if (!r.success) std.process.exit(2);
            }
            return;
        },
        .chaos => {
            try resolveTargetDual(allocator, &config);
            const ct = chaos.ChaosType.parse(config.chaos_type_str) orelse {
                std.debug.print("Error: unknown chaos type '{s}'. Expected 'kill' or 'stall'.\n", .{config.chaos_type_str});
                std.process.exit(1);
            };
            const r = try chaos.runChaos(allocator, config.url, config.target_ip, ct, config.connections, config.bind_ip);
            if (config.json_output) {
                try chaos.printChaosJson(r);
            }
            if (!r.success) std.process.exit(2);
            return;
        },
        .report => {
            if (config.grafana_dashboard) {
                const out_path = config.html_output orelse "grafana_dashboard.json";
                try report.exportGrafanaDashboard(allocator, out_path);
                return;
            }

            if (config.pair_output) |pair_path| {
                const client_path = config.timeseries_output orelse {
                    std.debug.print("Error: --pair-output requires --timeseries <client.jsonl>\n", .{});
                    return error.MissingArgumentValue;
                };
                const server_path = config.server_timeseries_output orelse {
                    std.debug.print("Error: --pair-output requires --server-timeseries <server.jsonl>\n", .{});
                    return error.MissingArgumentValue;
                };
                const pairing = @import("report/server_pairing.zig");
                const result = pairing.exportPairing(allocator, client_path, server_path, pair_path) catch |err| {
                    std.debug.print("Error: server pairing failed: {any}\n", .{err});
                    std.process.exit(1);
                };
                if (!config.json_output) {
                    std.debug.print("Server pairing: {s} ({d} windows, paired={d}, unpaired={d}, apps={d}, dropped_apps={d})\n", .{
                        pair_path, result.windows, result.paired_windows, result.unpaired_windows, result.apps_emitted, result.dropped_apps,
                    });
                }
                return;
            }

            if (config.report_input_json) |input_path| {
                try handleJsonReportConversion(allocator, input_path, config);
                return;
            }

            cli.Config.printReportHelp();
            return;
        },
        .adaptive => {
            try resolveTargetDual(allocator, &config);

            var zl_cfg = try config_mod.ZlbenchConfig.loadDefaultOrFile(allocator, config.config_file);
            defer zl_cfg.deinit();

            if (config.max_steps) |m| zl_cfg.adaptive.max_steps = m;

            const srv_rec_mod = @import("stats/server_sample_recorder.zig");
            var ad_rec_stop = std.atomic.Value(bool).init(false);
            var ad_rec_failed = std.atomic.Value(bool).init(false);
            var ad_rec_samples = std.atomic.Value(u64).init(0);
            var ad_rec_thread: ?std.Thread = null;
            var ad_recorder: srv_rec_mod.Recorder = undefined;
            if (config.server_mgmt_socket != null and config.server_timeseries_output != null) {
                ad_recorder = .{
                    .allocator = allocator,
                    .socket_path = config.server_mgmt_socket.?,
                    .output_path = config.server_timeseries_output.?,
                    .stop = &ad_rec_stop,
                    .failed = &ad_rec_failed,
                    .samples = &ad_rec_samples,
                };
                ad_rec_thread = std.Thread.spawn(.{}, srv_rec_mod.Recorder.run, .{&ad_recorder}) catch null;
            }
            defer if (ad_rec_thread) |t| {
                ad_rec_stop.store(true, .release);
                t.join();
            };
            const res = try adaptive.runAdaptive(allocator, zl_cfg, config);
            if (ad_rec_thread) |t| {
                ad_rec_stop.store(true, .release);
                t.join();
                ad_rec_thread = null;
            }
            if (config.server_timeseries_output) |sp| {
                if (!config.json_output) std.debug.print("Server samples: {s} ({d} rows, failed={})\n", .{ sp, ad_rec_samples.load(.monotonic), ad_rec_failed.load(.acquire) });
            }
            if (config.html_output != null or config.prom_output != null or config.markdown_output != null) {
                try report.exportAdaptiveReports(allocator, config.html_output, config.prom_output, config.markdown_output, res);
            }
            if (config.artifact_index_output) |index_path| {
                var coll = report.artifact_index.Collector{};
                coll.add("html", config.html_output);
                coll.add("prometheus", config.prom_output);
                coll.add("markdown", config.markdown_output);
                if (res.timeseries_written) coll.add("timeseries", config.timeseries_output);
                if (config.server_timeseries_output != null and !ad_rec_failed.load(.acquire)) {
                    coll.add("server_timeseries", config.server_timeseries_output);
                }
                const env = environ.Environment.capture(res.proto, "local", config.seed);
                report.artifact_index.writeToFile(allocator, index_path, .{
                    .run_id = env.run_id.slice(),
                    .timestamp = env.timestamp_utc.slice(),
                    .version = env.version.slice(),
                    .git_sha = env.git_sha.slice(),
                    .sut_sha = env.sut_sha.slice(),
                    .nodes = env.nodes.slice(),
                    .target_url = res.target_url,
                    .proto = res.proto,
                    .concurrency = res.peak_concurrency,
                    .valid = !res.circuit_broken,
                    .validity_reason = if (res.circuit_broken) "circuit_broken" else "ok",
                    .qps = res.peak_qps,
                    .p99_ms = res.knee_point_p99_ms,
                    .requests_completed = 0,
                    .requests_failed = 0,
                    .status_2xx = 0,
                    .errors_total = 0,
                    .timeseries_rows = if (res.timeseries_written) res.timeseries_rows else 0,
                    .artifacts = coll.slice(),
                }) catch |err| {
                    std.debug.print("warning: artifact index write failed ({s}): {any}\n", .{ index_path, err });
                };
                if (!config.json_output) std.debug.print("  [✓] Artifact index exported:        {s}\n", .{index_path});
            }
            return;
        },
        .ui => {
            if (comptime build_options.webui) {
                var zl_cfg = try config_mod.ZlbenchConfig.loadDefaultOrFile(allocator, config.config_file);
                defer zl_cfg.deinit();

                try lib.webui.startServer(allocator, config.ui_bind_ip, config.ui_port, zl_cfg);
            } else {
                featureDisabled("webui", "ui");
            }
            return;
        },
        .agent => {
            if (comptime build_options.agent) {
                const port = config.agent_port;
                // 评审 P2-10：并发额度可配（CLI --max-tasks / ZLBENCH_AGENT_MAX_TASKS）
                try lib.agent.startAgentDaemon(allocator, config.agent_bind_ip, port, config.agent_max_tasks);
            } else {
                featureDisabled("agent", "agent");
            }
            return;
        },
        // P3-15: 事务链子命令
        .transaction => {
            try resolveTargetDual(allocator, &config);

            // b5g: transaction 目前只是原型（transaction.zig 里有步骤解析与 JSON 提取，
            // 但多步串联尚未接进 runner）。此前这里声称"用 --data 传步骤即可跑链"，
            // 实际把那段 JSON 当请求体发了一次 —— 用户会以为拿到了事务链指标。
            // 把"没实现"说清楚，并对那段被承诺过的入参 fail-closed。
            if (config.data) |payload| {
                if (std.mem.indexOf(u8, payload, "\"steps\"") != null) {
                    std.debug.print(
                        "FATAL: transaction 多步步骤链尚未接入执行引擎（transaction.zig 仅为原型）。\n" ++
                            "       拒绝把 steps JSON 当请求体发送，否则产出的是单请求指标而非事务链指标。\n" ++
                            "       请改用 run/--data <body> 做单请求压测，或等待事务链实现。\n",
                        .{},
                    );
                    std.process.exit(2);
                }
            }

            std.debug.print(">>> Transaction Chain Benchmark [EXPERIMENTAL]: {s}\n", .{config.raw_url});
            std.debug.print("    Concurrency: {d} | Duration: {d:.1}s | Threads: {d}\n", .{
                config.connections, config.duration_s, config.threads,
            });
            std.debug.print(
                "    Note: 步骤链未接入引擎 —— 本次等价于单请求 run，指标不代表事务链。\n",
                .{},
            );

            // 事务链模式当前使用标准 run 引擎；步骤定义/变量插值能力见 transaction.zig（原型）
            const runner_mod = @import("scenarios/runner.zig");
            const result = try runner_mod.runEngine(allocator, config, config.json_output);

            if (config.json_output) {
                result.printJson();
            } else {
                result.printSummary(true);
            }
            return;
        },
        .ladder => {
            try resolveTargetDual(allocator, &config);

            var zl_cfg = try config_mod.ZlbenchConfig.loadDefaultOrFile(allocator, config.config_file);
            defer zl_cfg.deinit();

            // 合并命令行覆盖项
            if (config.gradients) |g| zl_cfg.ladder.gradients = g;
            if (config.cooldown_s) |c| zl_cfg.ladder.cooldown_s = c;
            if (config.duration_explicit) zl_cfg.ladder.duration_s = config.duration_s;
            if (config.threads_explicit) zl_cfg.ladder.threads = config.threads;
            if (config.repeat) |r| zl_cfg.ladder.repeat = r;
            if (config.keep_going) zl_cfg.ladder.stop_on_fail = false;

            try ladder.runLadder(allocator, zl_cfg, config);
            return;
        },
        .soak => {
            try resolveTargetDual(allocator, &config);

            var zl_cfg = try config_mod.ZlbenchConfig.loadDefaultOrFile(allocator, config.config_file);
            defer zl_cfg.deinit();

            // 合并命令行覆盖项
            if (config.duration_explicit) zl_cfg.soak.duration_s = config.duration_s;
            if (config.connections_explicit) zl_cfg.soak.concurrency = config.connections;
            if (config.interval_s) |i| zl_cfg.soak.interval_s = i;
            if (config.cooldown_s) |c| zl_cfg.soak.cooldown_s = c;

            try soak.runSoak(allocator, zl_cfg, config);
            return;
        },
        .run => {
            try resolveTargetDual(allocator, &config);

            if (config.url.is_tls and !config.verify_tls) {
                std.debug.print("warning: TLS certificate verification is DISABLED. " ++ "pass --verify-tls to enforce chain + hostname checks.\n", .{});
            }
            var effective_config = config;
            effective_config.collect_worker_affinity = config.json_output;
            effective_config.threads = @min(config.threads, config.connections);
            if (effective_config.threads == 0) effective_config.threads = 1;

            if (!config.json_output) {
                std.debug.print("===================================================================\n", .{});
                std.debug.print("zlbench v{s} - multi-protocol benchmark {s}\n", .{ ZLBENCH_VERSION, if (config.distributed) "[Distributed Mode]" else "" });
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

            var zl_cfg = try config_mod.ZlbenchConfig.loadDefaultOrFile(allocator, config.config_file);
            defer zl_cfg.deinit();

            // P3-2: 区间时序导出（CSV/JSONL）。单机走本地 SampleRecorder；
            // distributed 通过节点 live 遥测（SSH live-stderr / Agent sample_page）
            // 在控制机汇总为逐节点 JSONL 或对齐窗口 CSV。
            var ts_sink: ?timeseries.Sink = null;
            var dist_collector = dist_timeseries.Collector.init(allocator, config.timeseries_histogram);
            defer dist_collector.deinit();
            var dist_timeseries_written = false;
            var dist_timeseries_rows: usize = 0;
            if (config.timeseries_output) |path| {
                if (!config.distributed) {
                    ts_sink = if (config.timeseries_spool_bytes) |budget|
                        timeseries.Sink.openSpool(allocator, path, budget) catch null
                    else
                        try timeseries.Sink.open(allocator, path);
                }
            }
            defer if (ts_sink) |*s| s.close();
            var telemetry = if (config.live_stderr and !config.distributed) timeseries.Sink.stderrTelemetry() else null;

            // P2-3: 客户端饱和监控——先撞墙的常常是发压机本身
            var sat_monitor = saturation.Monitor.init(effective_config.proto != .h3);
            var recorder = runner.SampleRecorder{
                .allocator = allocator,
                .sink = if (ts_sink != null) &ts_sink.? else null,
                .telemetry = if (telemetry != null) &telemetry.? else null,
                .include_histogram = config.timeseries_histogram or telemetry != null,
                .monitor = if (config.distributed) null else &sat_monitor,
                .keep = config.html_output != null,
            };
            defer recorder.deinit();
            // 分布式模式没有本地区间采样：既不出时序，也不谎报客户端饱和
            const sample_hook: ?runner.SampleHook = if (config.distributed) null else recorder.hook(1.0);

            var server_rec_stop = std.atomic.Value(bool).init(false);
            var server_rec_failed = std.atomic.Value(bool).init(false);
            var server_rec_samples = std.atomic.Value(u64).init(0);
            var server_rec_thread: ?std.Thread = null;
            var server_recorder: @import("stats/server_sample_recorder.zig").Recorder = undefined;
            if (config.server_mgmt_socket != null and config.server_timeseries_output != null) {
                server_recorder = .{
                    .allocator = allocator,
                    .socket_path = config.server_mgmt_socket.?,
                    .output_path = config.server_timeseries_output.?,
                    .stop = &server_rec_stop,
                    .failed = &server_rec_failed,
                    .samples = &server_rec_samples,
                };
                server_rec_thread = std.Thread.spawn(.{}, @import("stats/server_sample_recorder.zig").Recorder.run, .{&server_recorder}) catch null;
            }
            defer {
                if (server_rec_thread) |t| {
                    server_rec_stop.store(true, .release);
                    t.join();
                }
            }
            var agg = if (config.distributed) blk: {
                const dist_obs = if (config.timeseries_output != null) dist_collector.observer() else null;
                break :blk cluster.runDistributedObserved(allocator, zl_cfg, effective_config, false, true, dist_obs) catch |err| switch (err) {
                    // 分发前置门（构建一致性 sha）拒绝是"运维可预期失败"：runDistributed
                    // 已经打印了带修复建议的 Error 行，再甩一段 Zig 栈回溯只会让人以为
                    // 工具自己崩了，把真正的原因淹没在噪声里。其余错误仍照常上抛。
                    error.RemoteBuildMismatch => std.process.exit(1),
                    error.GlobalRateBelowEndpointCount => {
                        std.debug.print("Error: --global-rate must be at least the number of selected endpoints\n", .{});
                        std.process.exit(1);
                    },
                    else => return err,
                };
            } else try runner.runEngineWithHook(allocator, effective_config, false, sample_hook);

            // 分布式采集路径（collect_per_node=true）把每 endpoint 明细挂在 agg.per_node 上，
            // host/bind_ip 借用 zl_cfg、error_msg 是独立 dupe；打印完成后必须显式释放堆。
            defer agg.freeReportDetails(allocator);

            // 把客户端侧结论并入聚合结果：critical 直接推翻样例有效性，
            // 因为这些数字测的是发压机的天花板，不是被测系统的能力。
            if (!config.distributed) sat_monitor.applyTo(&agg);
            if (server_rec_thread) |t| {
                server_rec_stop.store(true, .release);
                t.join();
                server_rec_thread = null;
                if (config.server_timeseries_output) |out_path| {
                    if (!config.json_output) {
                        std.debug.print("Server samples: {s} ({d} rows)\n", .{ out_path, server_rec_samples.load(.monotonic) });
                    }
                }
            }

            if (config.distributed) {
                if (config.timeseries_output) |path| {
                    if (dist_collector.writeToFile(path, config.timeseries_histogram)) |res| {
                        dist_timeseries_written = true;
                        dist_timeseries_rows = res.rows;
                        if (!config.json_output) {
                            std.debug.print("Timeseries:     {s} ({d} rows, {d} nodes, {d} duplicate samples, {d} write errors)\n", .{
                                path, res.rows, res.nodes, res.duplicate_samples, res.write_errors,
                            });
                        }
                        if (res.write_errors > 0) {
                            std.debug.print("warning: distributed timeseries write errors: {d}\n", .{res.write_errors});
                        }
                    } else |err| {
                        std.debug.print("warning: distributed timeseries write failed ({s}): {any}\n", .{ path, err });
                    }
                }
            }
            if (ts_sink) |*s| {
                if (!config.json_output) {
                    std.debug.print("Timeseries:     {s} ({d} rows, {d} write errors)\n", .{
                        config.timeseries_output.?, s.rows, s.write_errors,
                    });
                }
                if (s.write_errors > 0) {
                    std.debug.print("warning: {d} timeseries rows failed to write\n", .{s.write_errors});
                }
            }
            var server_pair_written = false;
            if (config.pair_output) |pair_path| {
                const client_is_jsonl = config.timeseries_output != null and timeseries.formatForPath(config.timeseries_output.?) == .jsonl;
                if (client_is_jsonl and config.server_timeseries_output != null) {
                    const pairing = @import("report/server_pairing.zig");
                    if (pairing.exportPairing(allocator, config.timeseries_output.?, config.server_timeseries_output.?, pair_path)) |pair_res| {
                        server_pair_written = true;
                        if (!config.json_output) {
                            std.debug.print("Server pairs:   {s} ({d} windows, paired={d}, unpaired={d}, apps={d}, dropped_apps={d})\n", .{
                                pair_path, pair_res.windows, pair_res.paired_windows, pair_res.unpaired_windows, pair_res.apps_emitted, pair_res.dropped_apps,
                            });
                        }
                    } else |err| {
                        std.debug.print("warning: server pairing failed: {any}\n", .{err});
                    }
                } else if (!config.json_output) {
                    std.debug.print("warning: --pair-output requires --timeseries <client.jsonl> and --server-timeseries\n", .{});
                }
            }

            // P3-1: 报告必须自证测量条件（机器/内核/sysctl/代码版本/节点）
            // 只有分布式运行才记录节点列表：单机跑本地 8080 却写 "192.168.2.31,..."
            // 会让报告把单机数字挂到集群头上。
            const nodes_owned = if (config.distributed) cluster.nodesDescription(allocator, &zl_cfg) catch null else null;
            defer if (nodes_owned) |n| allocator.free(n);
            const env = environ.Environment.capture(@tagName(config.proto), nodes_owned orelse "local", config.seed);

            if (config.json_output) {
                agg.printJsonWithEnv(&env);
            } else {
                agg.printSummary(config.show_latency);
                std.debug.print("Run ID:         {s} (v{s} @ {s}, {s})\n", .{
                    env.run_id.slice(), env.version.slice(), env.git_sha.slice(), env.timestamp_utc.slice(),
                });
            }

            if (config.html_output != null or config.prom_output != null or config.markdown_output != null or
                config.csv_output != null or config.junit_output != null)
            {
                const meta = report.ReportMetadata{
                    .target_url = config.raw_url,
                    .proto = @tagName(config.proto),
                    .timestamp = env.timestamp_utc.slice(),
                    .duration_s = config.duration_s,
                    .concurrency = config.connections,
                    .workers = effective_config.threads,
                    .sla_pass = agg.valid,
                    .sla_verdict = if (agg.valid) "PASS" else "FAIL",
                    .environment = &env,
                    .timeline = recorder.rows.items,
                };
                try report.exportRunReportsFull(allocator, config.html_output, config.prom_output, config.markdown_output, config.csv_output, config.junit_output, meta, &agg);
            }
            var server_sample_written = false;
            if (config.server_mgmt_socket) |sock_path| {
                const server_client = @import("stats/server_sample_client.zig");
                const server_parser = @import("stats/server_sample.zig");
                if (server_client.fetchAppRuntimeJson(allocator, sock_path, 2_000)) |raw_json| {
                    defer allocator.free(raw_json);
                    if (server_parser.parse(allocator, raw_json)) |parsed_sample| {
                        var sample = parsed_sample;
                        sample.deinit(allocator);
                        if (config.server_stats_output) |out_path| {
                            report.saveBufferToFile(allocator, out_path, raw_json) catch |err| {
                                std.debug.print("warning: server stats write failed ({s}): {any}\n", .{ out_path, err });
                            };
                            server_sample_written = true;
                        }
                    } else |err| {
                        std.debug.print("warning: server sample schema invalid from {s}: {any}\n", .{ sock_path, err });
                    }
                } else |err| {
                    std.debug.print("warning: server sample fetch failed from {s}: {any}\n", .{ sock_path, err });
                }
            }
            if (config.artifact_index_output) |index_path| {
                var artifacts_buf: [16]report.artifact_index.Artifact = undefined;
                var artifact_count: usize = 0;
                const add_artifact = struct {
                    fn add(buf: *[16]report.artifact_index.Artifact, count: *usize, kind: []const u8, path: ?[]const u8) void {
                        if (path) |p| {
                            if (p.len > 0 and count.* < buf.len) {
                                buf[count.*] = .{ .kind = kind, .path = p };
                                count.* += 1;
                            }
                        }
                    }
                }.add;
                add_artifact(&artifacts_buf, &artifact_count, "html", config.html_output);
                add_artifact(&artifacts_buf, &artifact_count, "prometheus", config.prom_output);
                add_artifact(&artifacts_buf, &artifact_count, "markdown", config.markdown_output);
                add_artifact(&artifacts_buf, &artifact_count, "csv", config.csv_output);
                add_artifact(&artifacts_buf, &artifact_count, "junit", config.junit_output);
                add_artifact(&artifacts_buf, &artifact_count, "timeseries", config.timeseries_output);
                if (server_sample_written) add_artifact(&artifacts_buf, &artifact_count, "server_stats", config.server_stats_output);
                if (config.server_timeseries_output != null and !server_rec_failed.load(.acquire)) {
                    add_artifact(&artifacts_buf, &artifact_count, "server_timeseries", config.server_timeseries_output);
                }
                if (server_pair_written) add_artifact(&artifacts_buf, &artifact_count, "server_pairs", config.pair_output);
                const errors_total = agg.errors_connect + agg.errors_timeout + agg.errors_read_write + agg.requests_failed;
                const p99_ms = if (agg.requests_completed > 0)
                    @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0
                else
                    0.0;
                const ts_rows: usize = if (ts_sink) |*s| s.rows else if (dist_timeseries_written) dist_timeseries_rows else 0;
                report.artifact_index.writeToFile(allocator, index_path, .{
                    .run_id = env.run_id.slice(),
                    .timestamp = env.timestamp_utc.slice(),
                    .version = env.version.slice(),
                    .git_sha = env.git_sha.slice(),
                    .sut_sha = env.sut_sha.slice(),
                    .nodes = env.nodes.slice(),
                    .target_url = config.raw_url,
                    .proto = @tagName(config.proto),
                    .duration_s = config.duration_s,
                    .concurrency = config.connections,
                    .workers = effective_config.threads,
                    .valid = agg.valid,
                    .validity_reason = agg.validity_reason,
                    .qps = agg.qps,
                    .p99_ms = p99_ms,
                    .requests_completed = agg.requests_completed,
                    .requests_failed = agg.requests_failed,
                    .status_2xx = agg.status_2xx,
                    .errors_total = errors_total,
                    .timeseries_rows = ts_rows,
                    .artifacts = artifacts_buf[0..artifact_count],
                }) catch |err| {
                    std.debug.print("warning: artifact index write failed ({s}): {any}\n", .{ index_path, err });
                };
                if (!config.json_output) {
                    std.debug.print("  [✓] Artifact index exported:        {s}\n", .{index_path});
                }
            }

            if (!agg.valid) std.process.exit(2);
        },
    }
}

const ImportedValidity = struct {
    valid: bool,
    reason: []const u8,
};

fn importedValidity(
    source_valid: ?bool,
    source_reason: ?[]const u8,
    requests_completed: u64,
    requests_failed: u64,
    errors_connect: u64,
    errors_timeout: u64,
    errors_read_write: u64,
) ImportedValidity {
    const transport_clean = errors_connect == 0 and errors_timeout == 0 and errors_read_write == 0;
    const valid = (source_valid orelse (requests_completed > 0 and requests_failed == 0)) and transport_clean;
    return .{
        .valid = valid,
        .reason = source_reason orelse if (valid) "ok" else "request_or_transport_errors",
    };
}

fn handleJsonReportConversion(allocator: std.mem.Allocator, input_path: []const u8, config: cli.Config) !void {
    const p_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{input_path}, 0);
    defer allocator.free(p_z);
    const fd = posix_c.open(p_z.ptr, posix_c.O_RDONLY);
    if (fd < 0) {
        std.debug.print("Error: cannot open input file '{s}'\n", .{input_path});
        std.process.exit(1);
    }
    defer _ = posix_c.close(fd);

    // 动态读取：不再受 128KB 固定缓冲限制（大 JSON 报告转换不再被截断）
    var file_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer file_buf.deinit(allocator);
    const chunk = allocator.alloc(u8, 65536) catch std.process.exit(1);
    defer allocator.free(chunk);
    while (true) {
        const n = posix_c.read(fd, chunk.ptr, chunk.len);
        if (n <= 0) break;
        file_buf.appendSlice(allocator, chunk[0..@intCast(n)]) catch std.process.exit(1);
    }
    const total_read = file_buf.items.len;
    if (total_read == 0) {
        std.debug.print("Error: input file '{s}' is empty\n", .{input_path});
        std.process.exit(1);
    }

    const json_content = file_buf.items;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_content, .{}) catch |err| {
        std.debug.print("Error: invalid JSON in '{s}': {}\n", .{ input_path, err });
        std.process.exit(1);
    };
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) {
        std.debug.print("Error: JSON root must be an object\n", .{});
        std.process.exit(1);
    }

    // 检测是否为 ladder 报告
    if (root.object.get("scenario")) |scen_v| {
        if (scen_v == .string and std.mem.eql(u8, scen_v.string, "ladder")) {
            const steps_v = root.object.get("steps") orelse {
                std.debug.print("Error: ladder JSON missing 'steps'\n", .{});
                return;
            };
            if (steps_v != .array) return;
            var steps_list: std.ArrayListUnmanaged(report.LadderStepData) = .empty;
            defer steps_list.deinit(allocator);

            for (steps_v.array.items) |item| {
                if (item != .object) continue;
                var step = report.LadderStepData{
                    .concurrency = 0,
                    .qps = 0,
                    .p50_ms = 0,
                    .p90_ms = 0,
                    .p99_ms = 0,
                    .errors = 0,
                    .error_rate_pct = 0,
                    .sla_pass = true,
                };
                if (item.object.get("concurrency")) |v| if (v == .integer) {
                    step.concurrency = @intCast(v.integer);
                };
                if (item.object.get("qps")) |v| {
                    if (v == .float) step.qps = v.float;
                    if (v == .integer) step.qps = @as(f64, @floatFromInt(v.integer));
                }
                if (item.object.get("p50_ms")) |v| {
                    if (v == .float) step.p50_ms = v.float;
                    if (v == .integer) step.p50_ms = @as(f64, @floatFromInt(v.integer));
                }
                if (item.object.get("p90_ms")) |v| {
                    if (v == .float) step.p90_ms = v.float;
                    if (v == .integer) step.p90_ms = @as(f64, @floatFromInt(v.integer));
                }
                if (item.object.get("p99_ms")) |v| {
                    if (v == .float) step.p99_ms = v.float;
                    if (v == .integer) step.p99_ms = @as(f64, @floatFromInt(v.integer));
                }
                if (item.object.get("errors")) |v| if (v == .integer) {
                    step.errors = @intCast(v.integer);
                };
                if (item.object.get("error_rate_pct")) |v| {
                    if (v == .float) step.error_rate_pct = v.float;
                    if (v == .integer) step.error_rate_pct = @as(f64, @floatFromInt(v.integer));
                }
                if (item.object.get("sla_pass")) |v| if (v == .bool) {
                    step.sla_pass = v.bool;
                };
                try steps_list.append(allocator, step);
            }

            const meta = report.ReportMetadata{
                .target_url = "JSON Import",
                .proto = "Auto",
                .sla_pass = true,
                .sla_verdict = "PASS",
            };
            try report.exportLadderReports(allocator, config.html_output, config.prom_output, config.markdown_output, meta, steps_list.items);
            if (config.artifact_index_output) |index_path| {
                var peak_qps: f64 = 0;
                var max_p99: f64 = 0;
                var total_errors: u64 = 0;
                var all_pass = true;
                for (steps_list.items) |step| {
                    peak_qps = @max(peak_qps, step.qps);
                    max_p99 = @max(max_p99, step.p99_ms);
                    total_errors +%= step.errors;
                    if (!step.sla_pass) all_pass = false;
                }
                var coll = report.artifact_index.Collector{};
                coll.add("html", config.html_output);
                coll.add("prometheus", config.prom_output);
                coll.add("markdown", config.markdown_output);
                try report.artifact_index.writeToFile(allocator, index_path, .{
                    .target_url = "JSON Import",
                    .proto = "Auto",
                    .valid = all_pass,
                    .validity_reason = if (all_pass) "ok" else "ladder_sla_fail",
                    .qps = peak_qps,
                    .p99_ms = max_p99,
                    .errors_total = total_errors,
                    .requests_failed = total_errors,
                    .artifacts = coll.slice(),
                });
                if (!config.json_output) std.debug.print("  [\u{2713}] Artifact index exported:        {s}\n", .{index_path});
            }
            return;
        }
    }

    // 默认作为 run 结果处理：重建 AggregatedMetrics 并导出
    var agg = metrics.AggregatedMetrics{};
    if (root.object.get("qps")) |v| {
        if (v == .float) agg.qps = v.float;
        if (v == .integer) agg.qps = @as(f64, @floatFromInt(v.integer));
    }
    if (root.object.get("throughput_mb_s")) |v| {
        if (v == .float) agg.throughput_mb_s = v.float;
        if (v == .integer) agg.throughput_mb_s = @as(f64, @floatFromInt(v.integer));
    }
    if (root.object.get("connections")) |v| if (v == .integer) {
        agg.concurrency = @intCast(v.integer);
    };
    if (root.object.get("duration_s")) |v| {
        if (v == .float) agg.duration_s = v.float;
        if (v == .integer) agg.duration_s = @as(f64, @floatFromInt(v.integer));
    }
    if (root.object.get("requests_completed")) |v| if (v == .integer) {
        agg.requests_completed = @intCast(v.integer);
    };
    if (root.object.get("requests_failed")) |v| if (v == .integer) {
        agg.requests_failed = @intCast(v.integer);
    };
    if (root.object.get("status_2xx")) |v| if (v == .integer) {
        agg.status_2xx = @intCast(v.integer);
    };
    if (root.object.get("status_3xx")) |v| if (v == .integer) {
        agg.status_3xx = @intCast(v.integer);
    };
    if (root.object.get("status_4xx")) |v| if (v == .integer) {
        agg.status_4xx = @intCast(v.integer);
    };
    if (root.object.get("status_5xx")) |v| if (v == .integer) {
        agg.status_5xx = @intCast(v.integer);
    };
    if (root.object.get("errors_connect")) |v| if (v == .integer) {
        agg.errors_connect = @intCast(v.integer);
    };
    if (root.object.get("errors_timeout")) |v| if (v == .integer) {
        agg.errors_timeout = @intCast(v.integer);
    };
    if (root.object.get("errors_read_write")) |v| if (v == .integer) {
        agg.errors_read_write = @intCast(v.integer);
    };
    // JSON imports must preserve the source run's fail-closed verdict. A report
    // can have every request completed while transport errors or client
    // saturation still make the sample invalid.
    var imported_valid: ?bool = null;
    var imported_reason: ?[]const u8 = null;
    if (root.object.get("valid")) |v| {
        if (v == .bool) imported_valid = v.bool;
    }
    if (root.object.get("validity_reason")) |v| {
        if (v == .string) imported_reason = v.string;
    }

    if (root.object.get("latency_ms")) |lat_obj| {
        if (lat_obj == .object) {
            if (lat_obj.object.get("min")) |v| {
                const f = if (v == .float) v.float else if (v == .integer) @as(f64, @floatFromInt(v.integer)) else 0.0;
                agg.latency.min_ns = @as(u64, @intFromFloat(f * 1_000_000.0));
            }
            if (lat_obj.object.get("max")) |v| {
                const f = if (v == .float) v.float else if (v == .integer) @as(f64, @floatFromInt(v.integer)) else 0.0;
                agg.latency.max_ns = @as(u64, @intFromFloat(f * 1_000_000.0));
            }
            if (lat_obj.object.get("p50")) |v| {
                const f = if (v == .float) v.float else if (v == .integer) @as(f64, @floatFromInt(v.integer)) else 0.0;
                agg.latency.record(@as(u64, @intFromFloat(f * 1_000_000.0)));
            }
            if (lat_obj.object.get("p99")) |v| {
                const f = if (v == .float) v.float else if (v == .integer) @as(f64, @floatFromInt(v.integer)) else 0.0;
                agg.latency.record(@as(u64, @intFromFloat(f * 1_000_000.0)));
            }
        }
    }
    const validity = importedValidity(
        imported_valid,
        imported_reason,
        agg.requests_completed,
        agg.requests_failed,
        agg.errors_connect,
        agg.errors_timeout,
        agg.errors_read_write,
    );
    agg.valid = validity.valid;
    agg.validity_reason = validity.reason;

    const meta = report.ReportMetadata{
        .target_url = "JSON Import",
        .proto = "Auto",
        .duration_s = agg.duration_s,
        .concurrency = agg.concurrency,
        .workers = agg.total_workers,
        .sla_pass = agg.valid,
        .sla_verdict = if (agg.valid) "PASS" else "FAIL",
    };
    try report.exportRunReports(allocator, config.html_output, config.prom_output, config.markdown_output, meta, &agg);
    if (config.artifact_index_output) |index_path| {
        var coll = report.artifact_index.Collector{};
        coll.add("html", config.html_output);
        coll.add("prometheus", config.prom_output);
        coll.add("markdown", config.markdown_output);
        coll.add("csv", config.csv_output);
        coll.add("junit", config.junit_output);
        const p99_ms = if (agg.requests_completed > 0)
            @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0
        else
            0.0;
        try report.artifact_index.writeToFile(allocator, index_path, .{
            .target_url = "JSON Import",
            .proto = "Auto",
            .duration_s = agg.duration_s,
            .concurrency = agg.concurrency,
            .workers = agg.total_workers,
            .valid = agg.valid,
            .validity_reason = agg.validity_reason,
            .qps = agg.qps,
            .p99_ms = p99_ms,
            .requests_completed = agg.requests_completed,
            .requests_failed = agg.requests_failed,
            .status_2xx = agg.status_2xx,
            .errors_total = agg.errors_connect + agg.errors_timeout + agg.errors_read_write + agg.requests_failed,
            .artifacts = coll.slice(),
        });
        if (!config.json_output) std.debug.print("  [\u{2713}] Artifact index exported:        {s}\n", .{index_path});
    }
}

test "main: ignoreSigPipe 让写已关闭管道返回 EPIPE 而不是打死进程" {
    ignoreSigPipe();
    var old = std.mem.zeroes(std.c.Sigaction);
    _ = std.c.sigaction(std.c.SIG.PIPE, null, &old);
    try std.testing.expectEqual(@as(usize, 1), @intFromPtr(old.handler.handler));

    var pfd: [2]std.c.fd_t = undefined;
    _ = std.c.pipe(&pfd);
    _ = std.c.close(pfd[0]); // 读端关闭 → 写会触发 SIGPIPE
    const n = std.c.write(pfd[1], "x", 1);
    try std.testing.expect(n < 0);
    const err: u16 = @intCast(std.c._errno().*); // @intCast 需要具名目标类型
    try std.testing.expectEqual(@as(u16, 32), err); // EPIPE
    _ = std.c.close(pfd[1]);
}

test "main: imported report preserves transport invalidity" {
    const invalid = importedValidity(true, null, 3000, 0, 0, 0, 12);
    try std.testing.expect(!invalid.valid);
    try std.testing.expectEqualStrings("request_or_transport_errors", invalid.reason);

    const source_reason = importedValidity(false, "client_cpu_saturated", 3000, 0, 0, 0, 0);
    try std.testing.expect(!source_reason.valid);
    try std.testing.expectEqualStrings("client_cpu_saturated", source_reason.reason);

    const clean = importedValidity(null, null, 3000, 0, 0, 0, 0);
    try std.testing.expect(clean.valid);
    try std.testing.expectEqualStrings("ok", clean.reason);
}

test {
    _ = @import("cli.zig");
    _ = @import("stats/metrics.zig");
    _ = @import("stats/ddsketch.zig");
    _ = @import("stats/environ.zig");
    _ = @import("stats/proc_sample.zig");
    _ = @import("stats/saturation.zig");
    _ = @import("report/timeseries.zig");
    _ = @import("config/toml.zig");
    _ = @import("config/config.zig");
    _ = @import("engine/http1.zig");
    _ = @import("engine/http2.zig");
    _ = @import("engine/worker.zig");
    _ = @import("proto/hpack.zig");
    _ = @import("proto/qpack.zig");
    _ = @import("proto/quic_client_tls.zig");
    _ = @import("engine/http3.zig");
    _ = @import("engine/websocket.zig");
    _ = @import("engine/grpc.zig");
    _ = @import("scenarios/runner.zig");
    _ = @import("scenarios/ladder.zig");
    _ = @import("scenarios/soak.zig");
    _ = @import("scenarios/baseline.zig");
    // 可选子系统按构建开关收集测试；核心分布式运行时经 scenarios 仍是必需依赖。
    if (comptime build_options.orchestrator) {
        _ = @import("orchestrator/cluster.zig");
        _ = @import("orchestrator/remote_exec.zig");
        _ = @import("orchestrator/cluster_manager.zig");
    }
    _ = @import("report/report.zig");
    _ = @import("report/artifact_index.zig");
    _ = @import("stats/server_sample.zig");
    _ = @import("stats/server_sample_client.zig");
    _ = @import("report/server_pairing.zig");
    _ = @import("orchestrator/dist_timeseries.zig");
    _ = @import("report/csv.zig");
    _ = @import("proto/address.zig");
    _ = @import("proto/http_request.zig");
    _ = @import("proto/websocket_frame.zig");
    _ = @import("proto/protobuf.zig");
    _ = @import("scenarios/template.zig");
    _ = @import("scenarios/transaction.zig");
    if (comptime build_options.webui) {
        _ = @import("webui/job_store.zig");
        _ = @import("webui/futex.zig");
        _ = @import("webui/http_util.zig");
        _ = @import("webui/jobs.zig");
        _ = @import("webui/jobs_baseline.zig");
        _ = @import("webui/routes.zig");
        _ = @import("webui/live_aggregate.zig");
    }
    if (comptime build_options.agent) {
        _ = @import("agent/agent.zig");
    }
    _ = @import("scenarios/capacity.zig");
    _ = @import("scenarios/chaos.zig");
    _ = @import("scenarios/adaptive.zig");
    _ = @import("security/guard.zig");
    if (comptime build_options.webui) {
        _ = @import("webui/webui.zig");
    }
    _ = @import("tests/integration_test.zig");
}
