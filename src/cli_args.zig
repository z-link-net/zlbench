//! CLI 参数解析：把 argv 解析为 Config。
//!
//! 从 cli.zig 拆出（参数解析与命令分发解耦）。Config/枚举类型以 comptime 参数注入，
//! 避免 cli_args 反向依赖 cli.zig 形成循环。

const std = @import("std");
const cli_parse = @import("cli_parse.zig");
const ZlbenchConfig = @import("config/config.zig").ZlbenchConfig;
const address_mod = @import("proto/address.zig");
const nextArg = cli_parse.nextArg;

pub fn parse(
    comptime ConfigT: type,
    comptime SubT: type,
    comptime ProtoT: type,
    comptime UrlT: type,
    comptime version: []const u8,
    allocator: std.mem.Allocator,
    args: []const []const u8,
) !ConfigT {
    var config = ConfigT{
        .threads = @max(1, std.Thread.getCpuCount() catch 4),
    };
    errdefer config.deinit(allocator);

    if (args.len <= 1) {
        ConfigT.printHelp();
        return ConfigT{ .subcommand = .help };
    }

    var start_idx: usize = 1;
    if (SubT.parse(args[1])) |sub| {
        config.subcommand = sub;
        start_idx = 2;
    }

    // 快捷命令分支
    if (config.subcommand == .version) {
        // 保留子参数：version --json 供分发前构建一致性门远端探测用
        config.sub_args = args[start_idx..];
        return config;
    }
    if (config.subcommand == .help) {
        if (args.len > 2) {
            if (SubT.parse(args[2])) |target_sub| {
                switch (target_sub) {
                    .ladder => ConfigT.printLadderHelp(),
                    .soak => ConfigT.printSoakHelp(),
                    .baseline => ConfigT.printBaselineHelp(),
                    .cluster => ConfigT.printClusterHelp(),
                    .capacity => ConfigT.printCapacityHelp(),
                    .doctor => ConfigT.printDoctorHelp(),
                    .chaos => ConfigT.printChaosHelp(),
                    .report => ConfigT.printReportHelp(),
                    .adaptive => ConfigT.printAdaptiveHelp(),
                    .ui => ConfigT.printUiHelp(),
                    .agent => ConfigT.printAgentHelp(),
                    else => ConfigT.printHelp(),
                }
                return config;
            }
        }
        ConfigT.printHelp();
        return config;
    }
    if (config.subcommand == .init or config.subcommand == .baseline or config.subcommand == .cluster) {
        // -C/--config 由 parseArgs 自己消费，必须从子参数里摘干净：
        // 实测 `zlbench cluster deploy -C zlbench.toml` 会把 "-C" 当成 sub_args[1]，
        // 也就是"要分发的本地二进制路径"，于是 sha256 算不出、scp 收到路径 "-C" 报 usage，
        // 一个纯粹的本机参数误用被伪装成远端/网络故障。其余 token（-o/-f/子命令位置参数）
        // 原样保留，交给各子命令自己解释。
        var rest = std.ArrayListUnmanaged([]const u8).empty;
        var j = start_idx;
        while (j < args.len) : (j += 1) {
            if (std.mem.eql(u8, args[j], "-C") or std.mem.eql(u8, args[j], "--config")) {
                j += 1;
                if (j < args.len) config.config_file = args[j];
                continue;
            }
            rest.append(allocator, args[j]) catch return error.OutOfMemory;
        }
        config.sub_args = try rest.toOwnedSlice(allocator);
        config.owned_sub_args = config.sub_args;
        return config;
    }

    var headers_list: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer headers_list.deinit(allocator);
    var method_explicit = false;
    var rate_explicit = false;

    var i: usize = start_idx;
    var raw_url: ?[]const u8 = null;

    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            switch (config.subcommand) {
                .ladder => ConfigT.printLadderHelp(),
                .soak => ConfigT.printSoakHelp(),
                .baseline => ConfigT.printBaselineHelp(),
                .cluster => ConfigT.printClusterHelp(),
                .capacity => ConfigT.printCapacityHelp(),
                .doctor => ConfigT.printDoctorHelp(),
                .chaos => ConfigT.printChaosHelp(),
                .report => ConfigT.printReportHelp(),
                .agent => ConfigT.printAgentHelp(),
                else => ConfigT.printHelp(),
            }
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            // P3-14: 版本信息输出
            std.debug.print("zlbench v{s}\n", .{version});
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "-D") or std.mem.eql(u8, arg, "--distributed")) {
            config.distributed = true;
        } else if (std.mem.eql(u8, arg, "-C") or std.mem.eql(u8, arg, "--config")) {
            _ = try nextArg(args, &i);
            config.config_file = args[i];
        } else if (std.mem.eql(u8, arg, "--scenario")) {
            _ = try nextArg(args, &i);
            config.scenario_mode = args[i];
        } else if (std.mem.eql(u8, arg, "--type")) {
            _ = try nextArg(args, &i);
            config.chaos_type_str = args[i];
        } else if (std.mem.eql(u8, arg, "-i") or std.mem.eql(u8, arg, "--iface") or std.mem.eql(u8, arg, "--interface")) {
            _ = try nextArg(args, &i);
            config.iface = args[i];
        } else if (std.mem.eql(u8, arg, "-g") or std.mem.eql(u8, arg, "--gradients")) {
            _ = try nextArg(args, &i);
            const grads = try cli_parse.parseGradients(allocator, args[i]);
            config.owned_gradients = grads;
            config.gradients = grads;
        } else if (std.mem.eql(u8, arg, "--cooldown")) {
            _ = try nextArg(args, &i);
            config.cooldown_s = try cli_parse.parseDuration(args[i]);
        } else if (std.mem.eql(u8, arg, "--interval")) {
            _ = try nextArg(args, &i);
            config.interval_s = try cli_parse.parseDuration(args[i]);
        } else if (std.mem.eql(u8, arg, "--repeat")) {
            _ = try nextArg(args, &i);
            config.repeat = @max(1, try std.fmt.parseInt(usize, args[i], 10));
        } else if (std.mem.eql(u8, arg, "--keep-going")) {
            config.keep_going = true;
        } else if (std.mem.eql(u8, arg, "--max-steps")) {
            _ = try nextArg(args, &i);
            config.max_steps = @max(1, try std.fmt.parseInt(usize, args[i], 10));
        } else if (std.mem.eql(u8, arg, "--sock-buf")) {
            _ = try nextArg(args, &i);
            config.sock_buf_kb = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--connections")) {
            _ = try nextArg(args, &i);
            config.connections = try std.fmt.parseInt(usize, args[i], 10);
            config.connections_explicit = true;
        } else if (std.mem.eql(u8, arg, "-s")) {
            _ = try nextArg(args, &i);
            if (config.subcommand == .capacity) {
                config.scenario_mode = args[i];
            } else {
                config.streams = try std.fmt.parseInt(usize, args[i], 10);
            }
        } else if (std.mem.eql(u8, arg, "--streams")) {
            _ = try nextArg(args, &i);
            config.streams = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "-P") or std.mem.eql(u8, arg, "--pipeline")) {
            _ = try nextArg(args, &i);
            config.pipeline = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--threads")) {
            _ = try nextArg(args, &i);
            config.threads = try std.fmt.parseInt(usize, args[i], 10);
            config.threads_explicit = true;
        } else if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--duration")) {
            _ = try nextArg(args, &i);
            config.duration_s = try cli_parse.parseDuration(args[i]);
            config.duration_explicit = true;
        } else if (std.mem.eql(u8, arg, "--warmup")) {
            _ = try nextArg(args, &i);
            config.warmup_s = try cli_parse.parseDuration(args[i]);
            config.warmup_explicit = true;
        } else if (std.mem.eql(u8, arg, "--start-at-ns")) {
            _ = try nextArg(args, &i);
            config.start_at_ns = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            _ = try nextArg(args, &i);
            config.timeout_s = try cli_parse.parseDuration(args[i]);
        } else if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--bind")) {
            _ = try nextArg(args, &i);
            config.bind_ip = args[i];
        } else if (std.mem.eql(u8, arg, "--cpu-offset")) {
            _ = try nextArg(args, &i);
            config.cpu_offset = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "-H") or std.mem.eql(u8, arg, "--header")) {
            _ = try nextArg(args, &i);
            try headers_list.append(allocator, args[i]);
        } else if (std.mem.eql(u8, arg, "-X") or std.mem.eql(u8, arg, "--method")) {
            _ = try nextArg(args, &i);
            config.method = args[i];
            method_explicit = true;
        } else if (std.mem.eql(u8, arg, "--data") or std.mem.eql(u8, arg, "--body")) {
            _ = try nextArg(args, &i);
            config.data = args[i];
            if (!method_explicit) {
                config.method = "POST";
            }
        } else if (std.mem.eql(u8, arg, "--payload-size")) {
            // P2-8: WebSocket 载荷大小（字节）
            _ = try nextArg(args, &i);
            config.payload_size = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--tfo") or std.mem.eql(u8, arg, "--tcp-fast-open")) {
            // P3-14: TCP Fast Open
            config.tcp_fast_open = true;
        } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--proto")) {
            _ = try nextArg(args, &i);
            config.proto = ProtoT.parse(args[i]) orelse return error.InvalidProtocol;
        } else if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--rate")) {
            _ = try nextArg(args, &i);
            config.rate_limit = try std.fmt.parseInt(u32, args[i], 10);
            rate_explicit = true;
        } else if (std.mem.eql(u8, arg, "--global-rate")) {
            _ = try nextArg(args, &i);
            config.global_rate_limit = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--nodes")) {
            _ = try nextArg(args, &i);
            // 解析逗号分隔的节点 IP 列表
            const nodes_str = args[i];
            var node_list: std.ArrayListUnmanaged([]const u8) = .empty;
            defer node_list.deinit(allocator);
            var it = std.mem.tokenizeScalar(u8, nodes_str, ',');
            while (it.next()) |node| {
                const trimmed = std.mem.trim(u8, node, " \t");
                if (trimmed.len > 0) try node_list.append(allocator, trimmed);
            }
            if (node_list.items.len > 0) {
                const owned = try allocator.alloc([]const u8, node_list.items.len);
                for (node_list.items, 0..) |n, idx| owned[idx] = n;
                config.owned_selected_nodes = owned;
                config.selected_nodes = owned;
            }
        } else if (std.mem.eql(u8, arg, "--latency")) {
            config.show_latency = true;
        } else if (std.mem.eql(u8, arg, "--tolerate-errors")) {
            config.tolerate_errors = true;
        } else if (std.mem.eql(u8, arg, "--verify-tls")) {
            config.verify_tls = true;
        } else if (std.mem.eql(u8, arg, "--ca-file")) {
            _ = try nextArg(args, &i);
            config.ca_file = args[i];
        } else if (std.mem.eql(u8, arg, "--allow-mldsa")) {
            config.allow_mldsa = true;
        } else if (std.mem.eql(u8, arg, "--crl-file")) {
            _ = try nextArg(args, &i);
            config.crl_file = args[i];
        } else if (std.mem.eql(u8, arg, "--json")) {
            config.json_output = true;
        } else if (std.mem.eql(u8, arg, "--h1")) {
            config.proto = .h1;
        } else if (std.mem.eql(u8, arg, "--h2")) {
            config.proto = .h2;
        } else if (std.mem.eql(u8, arg, "--h3")) {
            config.proto = .h3;
        } else if (std.mem.eql(u8, arg, "--ws") or std.mem.eql(u8, arg, "--websocket")) {
            config.proto = .ws;
        } else if (std.mem.eql(u8, arg, "--grpc")) {
            config.proto = .grpc;
        } else if (std.mem.eql(u8, arg, "-6") or std.mem.eql(u8, arg, "--ipv6") or std.mem.eql(u8, arg, "--prefer-ipv6")) {
            config.prefer_ipv6 = true;
        } else if (std.mem.eql(u8, arg, "-4") or std.mem.eql(u8, arg, "--ipv4")) {
            config.prefer_ipv6 = false;
        } else if (std.mem.eql(u8, arg, "--zlstack-dns")) {
            config.dns_resolver = .zlstack;
        } else if (std.mem.eql(u8, arg, "--dns-resolver")) {
            _ = try nextArg(args, &i);
            if (std.mem.eql(u8, args[i], "zlstack")) {
                config.dns_resolver = .zlstack;
            } else if (std.mem.eql(u8, args[i], "posix")) {
                config.dns_resolver = .posix;
            } else {
                return error.InvalidArgument;
            }
        } else if (std.mem.eql(u8, arg, "--html")) {
            _ = try nextArg(args, &i);
            config.html_output = args[i];
        } else if (std.mem.eql(u8, arg, "--export-prometheus") or std.mem.eql(u8, arg, "--prom")) {
            _ = try nextArg(args, &i);
            config.prom_output = args[i];
        } else if (std.mem.eql(u8, arg, "--markdown") or std.mem.eql(u8, arg, "--md")) {
            _ = try nextArg(args, &i);
            config.markdown_output = args[i];
        } else if (std.mem.eql(u8, arg, "--csv")) {
            _ = try nextArg(args, &i);
            config.csv_output = args[i];
        } else if (std.mem.eql(u8, arg, "--junit")) {
            _ = try nextArg(args, &i);
            config.junit_output = args[i];
        } else if (std.mem.eql(u8, arg, "--artifact-index")) {
            _ = try nextArg(args, &i);
            config.artifact_index_output = args[i];
        } else if (std.mem.eql(u8, arg, "--server-mgmt-socket")) {
            _ = try nextArg(args, &i);
            config.server_mgmt_socket = args[i];
        } else if (std.mem.eql(u8, arg, "--server-stats-output")) {
            _ = try nextArg(args, &i);
            config.server_stats_output = args[i];
        } else if (std.mem.eql(u8, arg, "--server-timeseries")) {
            _ = try nextArg(args, &i);
            config.server_timeseries_output = args[i];
        } else if (std.mem.eql(u8, arg, "--pair-output")) {
            _ = try nextArg(args, &i);
            config.pair_output = args[i];
        } else if (std.mem.eql(u8, arg, "--timeseries")) {
            _ = try nextArg(args, &i);
            config.timeseries_output = args[i];
            config.timeseries_spool_bytes = null;
        } else if (std.mem.eql(u8, arg, "--timeseries-spool")) {
            if (args.len - i < 3) return error.MissingArgumentValue;
            config.timeseries_output = args[i + 1];
            config.timeseries_spool_bytes = try std.fmt.parseInt(usize, args[i + 2], 10);
            config.timeseries_histogram = true;
            i += 2;
        } else if (std.mem.eql(u8, arg, "--timeseries-histogram")) {
            config.timeseries_histogram = true;
        } else if (std.mem.eql(u8, arg, "--live-stderr")) {
            config.live_stderr = true;
        } else if (std.mem.eql(u8, arg, "--seed")) {
            _ = try nextArg(args, &i);
            config.seed = try std.fmt.parseInt(u64, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--grafana-dashboard")) {
            config.grafana_dashboard = true;
        } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            _ = try nextArg(args, &i);
            config.html_output = args[i];
        } else if (std.mem.eql(u8, arg, "--init-concurrency")) {
            _ = try nextArg(args, &i);
            config.adaptive_init_concurrency = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--max-concurrency")) {
            _ = try nextArg(args, &i);
            config.adaptive_max_concurrency = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--step-duration")) {
            _ = try nextArg(args, &i);
            config.adaptive_step_duration = try cli_parse.parseDuration(args[i]);
        } else if (std.mem.eql(u8, arg, "--sla-p99")) {
            _ = try nextArg(args, &i);
            config.adaptive_sla_p99_ms = (try cli_parse.parseDuration(args[i])) * 1000.0;
        } else if (std.mem.eql(u8, arg, "--backoff")) {
            _ = try nextArg(args, &i);
            config.adaptive_backoff_ratio = try std.fmt.parseFloat(f64, args[i]);
        } else if (std.mem.eql(u8, arg, "--port")) {
            _ = try nextArg(args, &i);
            const p = try std.fmt.parseInt(u16, args[i], 10);
            config.ui_port = p;
            config.agent_port = p;
        } else if (std.mem.eql(u8, arg, "--host")) {
            _ = try nextArg(args, &i);
            config.ui_bind_ip = args[i];
            config.agent_bind_ip = args[i];
        } else if (std.mem.eql(u8, arg, "--max-tasks")) {
            _ = try nextArg(args, &i);
            const n = try std.fmt.parseInt(usize, args[i], 10);
            if (n == 0) return error.InvalidArgument;
            config.agent_max_tasks = n;
        } else if (config.subcommand == .report and config.report_input_json == null and !std.mem.startsWith(u8, arg, "-")) {
            config.report_input_json = arg;
        } else if (raw_url == null and !std.mem.startsWith(u8, arg, "-")) {
            raw_url = arg;
        } else {
            std.debug.print("Error: Unknown argument '{s}'\n", .{arg});
            return error.InvalidArgument;
        }
    }

    config.headers = try headers_list.toOwnedSlice(allocator);

    if (config.subcommand == .report or config.subcommand == .ui or config.subcommand == .agent) {
        return config;
    }

    // 如果未在命令行提供 URL，尝试从 TOML 配置中读取 target.url
    if (raw_url == null) {
        var loaded_cfg = ZlbenchConfig.loadDefaultOrFile(allocator, config.config_file) catch null;
        if (loaded_cfg) |*lc| {
            defer lc.deinit();
            if (lc.target.url.len > 0) {
                const owned_u = try allocator.dupe(u8, lc.target.url);
                config.raw_url_owned = owned_u;
                raw_url = owned_u;
            }
        }
    }

    if (raw_url == null) {
        if (config.subcommand == .doctor) {
            return config;
        }
        switch (config.subcommand) {
            .ladder => ConfigT.printLadderHelp(),
            .soak => ConfigT.printSoakHelp(),
            .capacity => ConfigT.printCapacityHelp(),
            .chaos => ConfigT.printChaosHelp(),
            .report => ConfigT.printReportHelp(),
            .adaptive => ConfigT.printAdaptiveHelp(),
            .ui => ConfigT.printUiHelp(),
            else => ConfigT.printHelp(),
        }
        return error.MissingUrl;
    }

    config.raw_url = raw_url.?;
    config.url = try UrlT.parse(raw_url.?);
    config.target_ip = config.url.host;
    config.is_ipv6 = config.url.is_ipv6;

    if (address_mod.parseIpLiteralOnly(allocator, config.url.host) catch null) |res| {
        config.target_ip = res.ip;
        config.target_ip_owned = res.ip;
        if (res.family == .ipv6) config.is_ipv6 = true;
    } else if (config.dns_resolver == .posix) {
        if (address_mod.resolveHostDualStack(allocator, config.url.host, config.prefer_ipv6)) |res| {
            config.target_ip = res.ip;
            config.target_ip_owned = res.ip;
            if (res.family == .ipv6) config.is_ipv6 = true;
        } else |_| {}
    }

    // 如果未指定协议，按 URL 推断：https 默认 HTTP/2，ws/grpc 自动识别
    if (config.proto == .auto) {
        if (std.mem.eql(u8, config.url.scheme, "ws") or std.mem.eql(u8, config.url.scheme, "wss")) {
            config.proto = .ws;
        } else if (std.mem.eql(u8, config.url.scheme, "grpc") or std.mem.eql(u8, config.url.scheme, "grpcs")) {
            config.proto = .grpc;
        } else if (config.url.is_tls) {
            config.proto = .h2;
        } else {
            config.proto = .h1;
        }
    }

    // 数值参数校验：fail-closed，避免静默空跑或非法配置
    if (config.connections == 0) {
        if (!@import("builtin").is_test) {
            std.debug.print("Error: --connections must be > 0\n", .{});
        }
        return error.InvalidArgument;
    }
    if (config.threads == 0) {
        std.debug.print("Error: --threads must be > 0\n", .{});
        return error.InvalidArgument;
    }
    if (config.streams == 0) {
        std.debug.print("Error: --streams must be > 0\n", .{});
        return error.InvalidArgument;
    }
    if (!std.math.isFinite(config.duration_s) or config.duration_s <= 0.0) {
        std.debug.print("Error: --duration must be > 0\n", .{});
        return error.InvalidArgument;
    }
    if (!std.math.isFinite(config.warmup_s) or config.warmup_s < 0.0) {
        std.debug.print("Error: --warmup must be >= 0\n", .{});
        return error.InvalidArgument;
    }
    if (!std.math.isFinite(config.timeout_s) or config.timeout_s <= 0.0) {
        std.debug.print("Error: --timeout must be > 0\n", .{});
        return error.InvalidArgument;
    }
    if (config.cooldown_s) |cd| {
        if (!std.math.isFinite(cd) or cd < 0.0) {
            std.debug.print("Error: --cooldown must be >= 0\n", .{});
            return error.InvalidArgument;
        }
    }
    if (config.interval_s) |iv| {
        if (!std.math.isFinite(iv) or iv <= 0.0) {
            std.debug.print("Error: --interval must be > 0\n", .{});
            return error.InvalidArgument;
        }
    }
    if (config.adaptive_step_duration) |sd| {
        if (!std.math.isFinite(sd) or sd <= 0.0) {
            std.debug.print("Error: --step-duration must be > 0\n", .{});
            return error.InvalidArgument;
        }
    }
    if (config.adaptive_sla_p99_ms) |p99| {
        if (!std.math.isFinite(p99) or p99 <= 0.0) {
            std.debug.print("Error: --sla-p99 must be > 0\n", .{});
            return error.InvalidArgument;
        }
    }
    if (config.adaptive_backoff_ratio) |br| {
        if (!std.math.isFinite(br) or br <= 0.0 or br >= 1.0) {
            std.debug.print("Error: --backoff must be between 0.0 and 1.0\n", .{});
            return error.InvalidArgument;
        }
    }

    // H3 客户端现已接入 zlquic 的证书链/主机名校验；ML-DSA 自签证书
    // 还需要显式 CA 与 allow_mldsa，避免“开了校验但实际无法验证”的静默空转。
    if (config.ca_file != null and config.proto != .h3) {
        if (!@import("builtin").is_test) {
            std.debug.print("Error: --ca-file is only supported for HTTP/3\n", .{});
        }
        return error.InvalidArgument;
    }
    if (config.allow_mldsa and config.proto != .h3) {
        if (!@import("builtin").is_test) {
            std.debug.print("Error: --allow-mldsa is only supported for HTTP/3\n", .{});
        }
        return error.InvalidArgument;
    }
    if (config.allow_mldsa and !config.verify_tls) {
        if (!@import("builtin").is_test) {
            std.debug.print("Error: --allow-mldsa requires --verify-tls\n", .{});
        }
        return error.InvalidArgument;
    }
    if (config.allow_mldsa and config.ca_file == null) {
        if (!@import("builtin").is_test) {
            std.debug.print("Error: --allow-mldsa requires --ca-file with the self-signed ML-DSA certificate\n", .{});
        }
        return error.InvalidArgument;
    }
    if (config.ca_file != null and !config.verify_tls) {
        if (!@import("builtin").is_test) {
            std.debug.print("Error: --ca-file requires --verify-tls\n", .{});
        }
        return error.InvalidArgument;
    }
    if (config.crl_file != null and config.proto != .h3) {
        if (!@import("builtin").is_test) {
            std.debug.print("Error: --crl-file is only supported for HTTP/3\n", .{});
        }
        return error.InvalidArgument;
    }
    if (config.crl_file != null and (!config.verify_tls or !config.allow_mldsa or config.ca_file == null)) {
        if (!@import("builtin").is_test) {
            std.debug.print("Error: --crl-file requires --verify-tls --allow-mldsa --ca-file\n", .{});
        }
        return error.InvalidArgument;
    }
    if (config.global_rate_limit) |rate| {
        if (rate == 0 or rate_explicit or !config.distributed or config.subcommand != .run or
            (config.proto != .h1 and config.proto != .h2 and config.proto != .h3))
        {
            if (!@import("builtin").is_test) {
                std.debug.print("Error: --global-rate requires a positive QPS for distributed H1/H2/H3 run and cannot be combined with --rate\n", .{});
            }
            return error.InvalidGlobalRate;
        }
    }

    return config;
}
