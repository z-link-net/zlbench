const std = @import("std");
pub const config_mod = @import("config/config.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
// P3-14: 从 build_options 获取版本号用于 --version/-V
const build_options = @import("build_options");
pub const ZLBENCH_VERSION = build_options.version;

pub const c = @cImport({
    @cInclude("arpa/inet.h");
    @cInclude("netdb.h");
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
});

pub const address_mod = @import("proto/address.zig");

/// 解析目标主机为 IPv4/IPv6 地址：支持字面量与双栈 DNS 解析
pub fn resolveHostIpv4(allocator: std.mem.Allocator, host: []const u8) ![]const u8 {
    const res = try address_mod.resolveHostDualStack(allocator, host, false);
    return res.ip;
}

pub fn resolveHostDual(allocator: std.mem.Allocator, host: []const u8, prefer_ipv6: bool) !address_mod.ResolvedHost {
    return address_mod.resolveHostDualStack(allocator, host, prefer_ipv6);
}

pub fn resolveHostZlstack(allocator: std.mem.Allocator, host: []const u8) !address_mod.ResolvedHost {
    return address_mod.resolveHostZlstack(allocator, host);
}

pub fn resolveHostZlstackDual(allocator: std.mem.Allocator, host: []const u8, prefer_ipv6: bool) !address_mod.ResolvedHost {
    return address_mod.resolveHostZlstackDual(allocator, host, prefer_ipv6);
}

pub const DnsResolver = enum {
    posix,
    zlstack,
};

pub const Protocol = enum {
    h1,
    h2,
    h3,
    ws,
    grpc,
    auto,

    pub fn parse(s: []const u8) ?Protocol {
        if (std.ascii.eqlIgnoreCase(s, "h1") or std.ascii.eqlIgnoreCase(s, "http1") or std.ascii.eqlIgnoreCase(s, "http/1.1")) return .h1;
        if (std.ascii.eqlIgnoreCase(s, "h2") or std.ascii.eqlIgnoreCase(s, "http2") or std.ascii.eqlIgnoreCase(s, "http/2")) return .h2;
        if (std.ascii.eqlIgnoreCase(s, "h3") or std.ascii.eqlIgnoreCase(s, "http3") or std.ascii.eqlIgnoreCase(s, "http/3")) return .h3;
        if (std.ascii.eqlIgnoreCase(s, "ws") or std.ascii.eqlIgnoreCase(s, "websocket")) return .ws;
        if (std.ascii.eqlIgnoreCase(s, "grpc")) return .grpc;
        if (std.ascii.eqlIgnoreCase(s, "auto")) return .auto;
        return null;
    }
};

pub const Subcommand = enum {
    run,
    ladder,
    soak,
    baseline,
    cluster,
    capacity,
    doctor,
    chaos,
    report,
    adaptive,
    ui,
    agent,
    // P3-15: 事务链子命令
    transaction,
    init,
    version,
    help,

    pub fn parse(s: []const u8) ?Subcommand {
        if (std.mem.eql(u8, s, "run")) return .run;
        if (std.mem.eql(u8, s, "ladder")) return .ladder;
        if (std.mem.eql(u8, s, "soak")) return .soak;
        if (std.mem.eql(u8, s, "baseline")) return .baseline;
        if (std.mem.eql(u8, s, "cluster")) return .cluster;
        if (std.mem.eql(u8, s, "capacity")) return .capacity;
        if (std.mem.eql(u8, s, "doctor")) return .doctor;
        if (std.mem.eql(u8, s, "chaos")) return .chaos;
        if (std.mem.eql(u8, s, "report")) return .report;
        if (std.mem.eql(u8, s, "adaptive")) return .adaptive;
        if (std.mem.eql(u8, s, "ui") or std.mem.eql(u8, s, "web")) return .ui;
        if (std.mem.eql(u8, s, "agent")) return .agent;
        // P3-15: 事务链
        if (std.mem.eql(u8, s, "transaction")) return .transaction;
        if (std.mem.eql(u8, s, "tx")) return .transaction;
        if (std.mem.eql(u8, s, "init")) return .init;
        if (std.mem.eql(u8, s, "version") or std.mem.eql(u8, s, "--version") or std.mem.eql(u8, s, "-v")) return .version;
        if (std.mem.eql(u8, s, "help") or std.mem.eql(u8, s, "--help") or std.mem.eql(u8, s, "-h")) return .help;
        return null;
    }
};

pub const ParsedUrl = struct {
    scheme: []const u8 = "http",
    host: []const u8 = "",
    port: u16 = 80,
    path: []const u8 = "/",
    is_tls: bool = false,
    is_ipv6: bool = false,

    pub fn parse(url: []const u8) !ParsedUrl {
        var scheme: []const u8 = "http";
        var rest = url;
        var is_tls = false;

        if (std.mem.startsWith(u8, url, "https://")) {
            scheme = "https";
            rest = url["https://".len..];
            is_tls = true;
        } else if (std.mem.startsWith(u8, url, "http://")) {
            scheme = "http";
            rest = url["http://".len..];
            is_tls = false;
        } else if (std.mem.startsWith(u8, url, "wss://")) {
            scheme = "wss";
            rest = url["wss://".len..];
            is_tls = true;
        } else if (std.mem.startsWith(u8, url, "ws://")) {
            scheme = "ws";
            rest = url["ws://".len..];
            is_tls = false;
        } else if (std.mem.startsWith(u8, url, "grpcs://")) {
            scheme = "grpcs";
            rest = url["grpcs://".len..];
            is_tls = true;
        } else if (std.mem.startsWith(u8, url, "grpc://")) {
            scheme = "grpc";
            rest = url["grpc://".len..];
            is_tls = false;
        }

        var host: []const u8 = "";
        var port: u16 = if (is_tls) 443 else 80;
        var path: []const u8 = "/";

        if (std.mem.indexOfScalar(u8, rest, '/')) |path_idx| {
            host = rest[0..path_idx];
            path = rest[path_idx..];
        } else {
            host = rest;
            path = "/";
        }

        var is_ipv6 = false;
        if (std.mem.startsWith(u8, host, "[")) {
            if (std.mem.indexOfScalar(u8, host, ']')) |end_bracket| {
                const ipv6_addr = host[1..end_bracket];
                if (end_bracket + 1 < host.len and host[end_bracket + 1] == ':') {
                    const port_str = host[end_bracket + 2 ..];
                    port = try std.fmt.parseInt(u16, port_str, 10);
                }
                host = ipv6_addr;
                is_ipv6 = true;
            }
        } else if (std.mem.indexOfScalar(u8, host, ':')) |colon_idx| {
            const port_str = host[colon_idx + 1 ..];
            port = try std.fmt.parseInt(u16, port_str, 10);
            host = host[0..colon_idx];
        }

        return ParsedUrl{
            .scheme = scheme,
            .host = host,
            .port = port,
            .path = path,
            .is_tls = is_tls,
            .is_ipv6 = is_ipv6,
        };
    }
};

pub const Config = struct {
    cancel_requested: ?*const std.atomic.Value(bool) = null,
    subcommand: Subcommand = .run,
    config_file: ?[]const u8 = null,
    url: ParsedUrl = .{},
    raw_url: []const u8 = "",
    raw_url_owned: ?[]u8 = null,
    // 目标 IPv4/IPv6 地址（字面量或 DNS 解析结果），引擎建立连接使用；
    // url.host 保留用于 Host 头 / SNI
    target_ip: []const u8 = "",
    target_ip_owned: ?[]const u8 = null,
    is_ipv6: bool = false,
    prefer_ipv6: bool = false,
    dns_resolver: DnsResolver = .posix,
    connections: usize = 100,
    streams: usize = 1,
    threads: usize = 4,
    duration_s: f64 = 10.0,
    warmup_s: f64 = 0.0,
    /// 是否显式指定 --warmup；未指定时由引擎按 20% 时长自动预热。
    warmup_explicit: bool = false,
    timeout_s: f64 = 10.0,
    /// 集群启动栅栏：所有节点对齐到该墙钟时刻（CLOCK_REALTIME 纳秒）再开跑。
    /// 0 表示不对齐（单机默认）。
    start_at_ns: u64 = 0,
    bind_ip: ?[]const u8 = null,
    pipeline: usize = 1,
    proto: Protocol = .auto,
    rate_limit: u32 = 0,
    global_rate_limit: ?u32 = null,
    show_latency: bool = false,
    json_output: bool = false,
    cpu_offset: usize = 0,
    collect_worker_affinity: bool = false,
    method: []const u8 = "GET",
    headers: []const []const u8 = &.{},
    data: ?[]const u8 = null,
    // P2-8: WebSocket --payload-size 参数——生成指定大小的随机载荷替代默认 "ping"
    payload_size: usize = 0,
    // P3-14: TCP Fast Open 支持——在 SYN 中携带数据，省 1 RTT
    tcp_fast_open: bool = false,
    // 放宽校验门禁：保留守恒/窗口检查，但忽略非 2xx 与传输错误导致的 fail-closed
    tolerate_errors: bool = false,
    verify_tls: bool = false,
    /// H3 自定义 CA（PEM）；仅 `--verify-tls --h3` 生效。
    ca_file: ?[]const u8 = null,
    /// H3 实验性 ML-DSA-65 证书校验；需同时提供 --verify-tls 与 --ca-file。
    allow_mldsa: bool = false,
    /// H3 ML-DSA CRL 文件（PEM/DER）；需同时提供 --allow-mldsa/--ca-file/--verify-tls。
    crl_file: ?[]const u8 = null,

    // 阶梯重复次数 / 失败后是否继续（None = 用 TOML 真源）
    repeat: ?usize = null,
    keep_going: bool = false,
    // 自适应搜索步数上限（None = 用 TOML 真源）
    max_steps: ?usize = null,
    /// 内核 socket 收发缓冲（KB）。0 = 按协议默认（H1 512KB / H2 1MB / H3 4MB），
    /// 高 BDP 链路或突发型流量可用 --sock-buf 显式放大。
    sock_buf_kb: u32 = 0,
    /// 随机化种子（0 = 运行时按墙钟生成）。记录进 environment 段，
    /// 保证「同参数可复现」时有据可查。
    seed: u64 = 0,

    // 场景参数扩展
    gradients: ?[]const usize = null,
    owned_gradients: ?[]usize = null,
    cooldown_s: ?f64 = null,
    interval_s: ?f64 = null,
    sub_args: []const []const u8 = &.{},
    // cluster/init/baseline 分支里 sub_args 是过滤 -C 后新分配的切片；
    // version 分支里它是指向 argv 的借用。所有权必须区分，否则 deinit 会 free 非法内存或漏放。
    owned_sub_args: ?[]const []const u8 = null,

    // 分布式编排标记
    distributed: bool = false,

    // 分布式节点筛选：命令行 --nodes 指定的逗号分隔 IP 列表。
    // 为 null 时使用配置文件中的全部节点；非空时只使用匹配的 ssh_host 节点。
    selected_nodes: ?[]const []const u8 = null,
    owned_selected_nodes: ?[][]const u8 = null,

    // 差异化场景参数 (Phase 4: capacity / doctor / chaos)
    scenario_mode: []const u8 = "all",
    chaos_type_str: []const u8 = "kill",
    iface: ?[]const u8 = null,

    // 报告与可视化参数 (Phase 5: Option E)
    html_output: ?[]const u8 = null,
    prom_output: ?[]const u8 = null,
    markdown_output: ?[]const u8 = null,
    /// CI 友好输出：CSV（数据分析）与 JUnit XML（Jenkins/GitLab 测试报告）
    csv_output: ?[]const u8 = null,
    junit_output: ?[]const u8 = null,
    /// 区间时序导出（P3-2）：`.jsonl` 走 JSONL，其余按 CSV。
    /// 按秒记录 qps/requests/errors/p50/p99/rss/fds/cpu，用于定位拐点。
    timeseries_output: ?[]const u8 = null,
    timeseries_histogram: bool = false,
    timeseries_spool_bytes: ?usize = null,
    live_stderr: bool = false,
    grafana_dashboard: bool = false,
    report_input_json: ?[]const u8 = null,

    // 动态自适应打流闭环参数 (Option G)
    adaptive_init_concurrency: ?usize = null,
    adaptive_max_concurrency: ?usize = null,
    adaptive_step_duration: ?f64 = null,
    adaptive_sla_p99_ms: ?f64 = null,
    adaptive_backoff_ratio: ?f64 = null,

    // WebUI 实时交互控制台参数 (Option F)
    ui_port: u16 = 8091,
    /// b5f: 默认只听回环。对外暴露必须显式 --host，且强制要求 ZLBENCH_API_TOKEN。
    ui_bind_ip: []const u8 = "127.0.0.1", // allow-hardcoded: secure default bind, overridable by CLI/env

    // Enterprise Agent Daemon 参数 (v1.0.0)
    agent_port: u16 = 9091,
    /// b5f: 同 ui —— 默认回环，跨机调度需显式 --host 0.0.0.0 + 令牌。
    agent_bind_ip: []const u8 = "127.0.0.1", // allow-hardcoded: secure default bind, overridable by CLI/env
    /// 评审 P2-10：单个 agent 进程可同时承载的任务数（默认 1 = 旧语义）。
    /// 也可用 ZLBENCH_AGENT_MAX_TASKS 给，CLI 显式值优先。
    agent_max_tasks: usize = 1,

    // 追踪显式命令行覆盖标记
    duration_explicit: bool = false,
    connections_explicit: bool = false,
    threads_explicit: bool = false,

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        if (self.headers.len > 0) {
            allocator.free(self.headers);
            self.headers = &.{};
        }
        if (self.owned_gradients) |g| {
            allocator.free(g);
            self.owned_gradients = null;
            self.gradients = null;
        }
        if (self.owned_sub_args) |a| {
            allocator.free(a);
            self.owned_sub_args = null;
        }
        if (self.raw_url_owned) |u| {
            allocator.free(u);
            self.raw_url_owned = null;
        }
        if (self.target_ip_owned) |ip| {
            allocator.free(ip);
            self.target_ip_owned = null;
        }
        if (self.owned_selected_nodes) |nodes| {
            allocator.free(nodes);
            self.owned_selected_nodes = null;
            self.selected_nodes = null;
        }
    }

    pub fn parseArgs(allocator: std.mem.Allocator, args: []const []const u8) !Config {
        var config = Config{
            .threads = @max(1, std.Thread.getCpuCount() catch 4),
        };
        errdefer config.deinit(allocator);

        if (args.len <= 1) {
            printHelp();
            return Config{ .subcommand = .help };
        }

        var start_idx: usize = 1;
        if (Subcommand.parse(args[1])) |sub| {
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
                if (Subcommand.parse(args[2])) |target_sub| {
                    switch (target_sub) {
                        .ladder => printLadderHelp(),
                        .soak => printSoakHelp(),
                        .baseline => printBaselineHelp(),
                        .cluster => printClusterHelp(),
                        .capacity => printCapacityHelp(),
                        .doctor => printDoctorHelp(),
                        .chaos => printChaosHelp(),
                        .report => printReportHelp(),
                        .adaptive => printAdaptiveHelp(),
                        .ui => printUiHelp(),
                        .agent => printAgentHelp(),
                        else => printHelp(),
                    }
                    return config;
                }
            }
            printHelp();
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
                    .ladder => printLadderHelp(),
                    .soak => printSoakHelp(),
                    .baseline => printBaselineHelp(),
                    .cluster => printClusterHelp(),
                    .capacity => printCapacityHelp(),
                    .doctor => printDoctorHelp(),
                    .chaos => printChaosHelp(),
                    .agent => printAgentHelp(),
                    else => printHelp(),
                }
                std.process.exit(0);
            } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
                // P3-14: 版本信息输出
                std.debug.print("zlbench v{s}\n", .{ZLBENCH_VERSION});
                std.process.exit(0);
            } else if (std.mem.eql(u8, arg, "-D") or std.mem.eql(u8, arg, "--distributed")) {
                config.distributed = true;
            } else if (std.mem.eql(u8, arg, "-C") or std.mem.eql(u8, arg, "--config")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.config_file = args[i];
            } else if (std.mem.eql(u8, arg, "--scenario")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.scenario_mode = args[i];
            } else if (std.mem.eql(u8, arg, "--type")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.chaos_type_str = args[i];
            } else if (std.mem.eql(u8, arg, "-i") or std.mem.eql(u8, arg, "--iface") or std.mem.eql(u8, arg, "--interface")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.iface = args[i];
            } else if (std.mem.eql(u8, arg, "-g") or std.mem.eql(u8, arg, "--gradients")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                const grads = try parseGradients(allocator, args[i]);
                config.owned_gradients = grads;
                config.gradients = grads;
            } else if (std.mem.eql(u8, arg, "--cooldown")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.cooldown_s = try parseDuration(args[i]);
            } else if (std.mem.eql(u8, arg, "--interval")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.interval_s = try parseDuration(args[i]);
            } else if (std.mem.eql(u8, arg, "--repeat")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.repeat = @max(1, try std.fmt.parseInt(usize, args[i], 10));
            } else if (std.mem.eql(u8, arg, "--keep-going")) {
                config.keep_going = true;
            } else if (std.mem.eql(u8, arg, "--max-steps")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.max_steps = @max(1, try std.fmt.parseInt(usize, args[i], 10));
            } else if (std.mem.eql(u8, arg, "--sock-buf")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.sock_buf_kb = try std.fmt.parseInt(u32, args[i], 10);
            } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--connections")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.connections = try std.fmt.parseInt(usize, args[i], 10);
                config.connections_explicit = true;
            } else if (std.mem.eql(u8, arg, "-s")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                if (config.subcommand == .capacity) {
                    config.scenario_mode = args[i];
                } else {
                    config.streams = try std.fmt.parseInt(usize, args[i], 10);
                }
            } else if (std.mem.eql(u8, arg, "--streams")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.streams = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, arg, "-P") or std.mem.eql(u8, arg, "--pipeline")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.pipeline = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--threads")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.threads = try std.fmt.parseInt(usize, args[i], 10);
                config.threads_explicit = true;
            } else if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--duration")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.duration_s = try parseDuration(args[i]);
                config.duration_explicit = true;
            } else if (std.mem.eql(u8, arg, "--warmup")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.warmup_s = try parseDuration(args[i]);
                config.warmup_explicit = true;
            } else if (std.mem.eql(u8, arg, "--start-at-ns")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.start_at_ns = try std.fmt.parseInt(u64, args[i], 10);
            } else if (std.mem.eql(u8, arg, "--timeout")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.timeout_s = try parseDuration(args[i]);
            } else if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--bind")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.bind_ip = args[i];
            } else if (std.mem.eql(u8, arg, "--cpu-offset")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.cpu_offset = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, arg, "-H") or std.mem.eql(u8, arg, "--header")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                try headers_list.append(allocator, args[i]);
            } else if (std.mem.eql(u8, arg, "-X") or std.mem.eql(u8, arg, "--method")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.method = args[i];
                method_explicit = true;
            } else if (std.mem.eql(u8, arg, "--data") or std.mem.eql(u8, arg, "--body")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.data = args[i];
                if (!method_explicit) {
                    config.method = "POST";
                }
            } else if (std.mem.eql(u8, arg, "--payload-size")) {
                // P2-8: WebSocket payload size (bytes)
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.payload_size = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, arg, "--tfo") or std.mem.eql(u8, arg, "--tcp-fast-open")) {
                // P3-14: TCP Fast Open
                config.tcp_fast_open = true;
            } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--proto")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.proto = Protocol.parse(args[i]) orelse return error.InvalidProtocol;
            } else if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--rate")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.rate_limit = try std.fmt.parseInt(u32, args[i], 10);
                rate_explicit = true;
            } else if (std.mem.eql(u8, arg, "--global-rate")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.global_rate_limit = try std.fmt.parseInt(u32, args[i], 10);
            } else if (std.mem.eql(u8, arg, "--nodes")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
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
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.ca_file = args[i];
            } else if (std.mem.eql(u8, arg, "--allow-mldsa")) {
                config.allow_mldsa = true;
            } else if (std.mem.eql(u8, arg, "--crl-file")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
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
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                if (std.mem.eql(u8, args[i], "zlstack")) {
                    config.dns_resolver = .zlstack;
                } else if (std.mem.eql(u8, args[i], "posix")) {
                    config.dns_resolver = .posix;
                } else {
                    return error.InvalidArgument;
                }
            } else if (std.mem.eql(u8, arg, "--html")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.html_output = args[i];
            } else if (std.mem.eql(u8, arg, "--export-prometheus") or std.mem.eql(u8, arg, "--prom")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.prom_output = args[i];
            } else if (std.mem.eql(u8, arg, "--markdown") or std.mem.eql(u8, arg, "--md")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.markdown_output = args[i];
            } else if (std.mem.eql(u8, arg, "--csv")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.csv_output = args[i];
            } else if (std.mem.eql(u8, arg, "--junit")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.junit_output = args[i];
            } else if (std.mem.eql(u8, arg, "--timeseries")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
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
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.seed = try std.fmt.parseInt(u64, args[i], 10);
            } else if (std.mem.eql(u8, arg, "--grafana-dashboard")) {
                config.grafana_dashboard = true;
            } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.html_output = args[i];
            } else if (std.mem.eql(u8, arg, "--init-concurrency")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.adaptive_init_concurrency = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, arg, "--max-concurrency")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.adaptive_max_concurrency = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, arg, "--step-duration")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.adaptive_step_duration = try parseDuration(args[i]);
            } else if (std.mem.eql(u8, arg, "--sla-p99")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.adaptive_sla_p99_ms = (try parseDuration(args[i])) * 1000.0;
            } else if (std.mem.eql(u8, arg, "--backoff")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.adaptive_backoff_ratio = try std.fmt.parseFloat(f64, args[i]);
            } else if (std.mem.eql(u8, arg, "--port")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                const p = try std.fmt.parseInt(u16, args[i], 10);
                config.ui_port = p;
                config.agent_port = p;
            } else if (std.mem.eql(u8, arg, "--host")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.ui_bind_ip = args[i];
                config.agent_bind_ip = args[i];
            } else if (std.mem.eql(u8, arg, "--max-tasks")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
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
                .ladder => printLadderHelp(),
                .soak => printSoakHelp(),
                .capacity => printCapacityHelp(),
                .chaos => printChaosHelp(),
                .report => printReportHelp(),
                .adaptive => printAdaptiveHelp(),
                .ui => printUiHelp(),
                else => printHelp(),
            }
            return error.MissingUrl;
        }

        config.raw_url = raw_url.?;
        config.url = try ParsedUrl.parse(raw_url.?);
        config.target_ip = config.url.host;
        config.is_ipv6 = config.url.is_ipv6;

        if (address_mod.parseIpLiteralOnly(allocator, config.url.host) catch null) |res| {
            config.target_ip = res.ip;
            config.target_ip_owned = res.ip;
            if (res.family == .ipv6) config.is_ipv6 = true;
        } else if (config.dns_resolver == .posix) {
            if (resolveHostDual(allocator, config.url.host, config.prefer_ipv6)) |res| {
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

    pub fn parseGradients(allocator: std.mem.Allocator, s: []const u8) ![]usize {
        var list: std.ArrayListUnmanaged(usize) = .empty;
        errdefer list.deinit(allocator);

        var it = std.mem.splitScalar(u8, s, ',');
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t\r\n");
            if (trimmed.len == 0) continue;
            const val = try std.fmt.parseInt(usize, trimmed, 10);
            try list.append(allocator, val);
        }
        if (list.items.len == 0) return error.InvalidArgument;
        return list.toOwnedSlice(allocator);
    }

    pub fn parseDuration(s: []const u8) !f64 {
        if (s.len == 0) return error.InvalidDuration;
        const v: f64 = if (std.mem.endsWith(u8, s, "ms"))
            (try std.fmt.parseFloat(f64, s[0 .. s.len - 2])) / 1000.0
        else if (std.mem.endsWith(u8, s, "us"))
            (try std.fmt.parseFloat(f64, s[0 .. s.len - 2])) / 1_000_000.0
        else if (std.mem.endsWith(u8, s, "s"))
            try std.fmt.parseFloat(f64, s[0 .. s.len - 1])
        else if (std.mem.endsWith(u8, s, "m"))
            (try std.fmt.parseFloat(f64, s[0 .. s.len - 1])) * 60.0
        else if (std.mem.endsWith(u8, s, "h"))
            (try std.fmt.parseFloat(f64, s[0 .. s.len - 1])) * 3600.0
        else if (std.mem.endsWith(u8, s, "d"))
            (try std.fmt.parseFloat(f64, s[0 .. s.len - 1])) * 86400.0
        else
            try std.fmt.parseFloat(f64, s);

        if (!std.math.isFinite(v) or v < 0.0) return error.InvalidDuration;
        return v;
    }

    const cli_help = @import("cli_help.zig");
    pub const printHelp = cli_help.printHelp;
    pub const printLadderHelp = cli_help.printLadderHelp;
    pub const printSoakHelp = cli_help.printSoakHelp;
    pub const printBaselineHelp = cli_help.printBaselineHelp;
    pub const printClusterHelp = cli_help.printClusterHelp;
    pub const printCapacityHelp = cli_help.printCapacityHelp;
    pub const printDoctorHelp = cli_help.printDoctorHelp;
    pub const printChaosHelp = cli_help.printChaosHelp;
    pub const printReportHelp = cli_help.printReportHelp;
    pub const printAdaptiveHelp = cli_help.printAdaptiveHelp;
    pub const printUiHelp = cli_help.printUiHelp;
    pub const printAgentHelp = cli_help.printAgentHelp;
};

test "cli: ParsedUrl with port and path" {
    const u = try ParsedUrl.parse("https://192.168.2.148:8443/api/test");
    try std.testing.expectEqualStrings("https", u.scheme);
    try std.testing.expectEqualStrings("192.168.2.148", u.host);
    try std.testing.expectEqual(@as(u16, 8443), u.port);
    try std.testing.expectEqualStrings("/api/test", u.path);
    try std.testing.expect(u.is_tls);
}

test "cli: Config argument parsing default run" {
    const args = [_][]const u8{
        "zlbench",
        "-c",
        "500",
        "-s",
        "20",
        "-t",
        "2",
        "-d",
        "15s",
        "-b",
        "192.168.2.31",
        "--h3",
        "https://192.168.2.148:8443/",
    };
    var cfg = try Config.parseArgs(std.testing.allocator, &args);
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expectEqual(Subcommand.run, cfg.subcommand);
    try std.testing.expectEqual(@as(usize, 500), cfg.connections);
    try std.testing.expectEqual(@as(usize, 20), cfg.streams);
    try std.testing.expectEqual(@as(usize, 2), cfg.threads);
    try std.testing.expectEqual(@as(f64, 15.0), cfg.duration_s);
    try std.testing.expectEqualStrings("192.168.2.31", cfg.bind_ip.?);
    try std.testing.expectEqual(Protocol.h3, cfg.proto);
    try std.testing.expectEqual(@as(u16, 8443), cfg.url.port);
}

test "cli: Config subcommand ladder parsing" {
    const args = [_][]const u8{
        "zlbench",
        "ladder",
        "-g",
        "1000,5000,10000",
        "--cooldown",
        "3s",
        "-d",
        "5s",
        "http://127.0.0.1:8080/",
    };
    var cfg = try Config.parseArgs(std.testing.allocator, &args);
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expectEqual(Subcommand.ladder, cfg.subcommand);
    try std.testing.expect(cfg.gradients != null);
    try std.testing.expectEqual(@as(usize, 3), cfg.gradients.?.len);
    try std.testing.expectEqual(@as(usize, 1000), cfg.gradients.?[0]);
    try std.testing.expectEqual(@as(usize, 5000), cfg.gradients.?[1]);
    try std.testing.expectEqual(@as(usize, 10000), cfg.gradients.?[2]);
    try std.testing.expectEqual(@as(f64, 3.0), cfg.cooldown_s.?);
    try std.testing.expectEqual(@as(f64, 5.0), cfg.duration_s);
}

test "cli: global rate requires a distributed HTTP run and excludes per-endpoint rate" {
    const allocator = std.testing.allocator;
    const url = "http://127.0.0.1/";
    var cfg = try Config.parseArgs(allocator, &.{ "zlbench", "run", "-D", "--global-rate", "61", url });
    defer cfg.deinit(allocator);
    try std.testing.expectEqual(@as(?u32, 61), cfg.global_rate_limit);
    try std.testing.expectEqual(@as(u32, 0), cfg.rate_limit);
    try std.testing.expectError(error.InvalidGlobalRate, Config.parseArgs(allocator, &.{ "zlbench", "--global-rate", "61", url }));
    try std.testing.expectError(error.InvalidGlobalRate, Config.parseArgs(allocator, &.{ "zlbench", "-D", "--global-rate", "0", url }));
    try std.testing.expectError(error.InvalidGlobalRate, Config.parseArgs(allocator, &.{ "zlbench", "-D", "--global-rate", "61", "--rate", "0", url }));
    try std.testing.expectError(error.InvalidGlobalRate, Config.parseArgs(allocator, &.{ "zlbench", "-D", "--rate", "10", "--global-rate", "61", url }));
}

test "cli: Config subcommand soak parsing" {
    const args = [_][]const u8{
        "zlbench",
        "soak",
        "-c",
        "5000",
        "-d",
        "30m",
        "--interval",
        "10s",
        "http://127.0.0.1:8080/",
    };
    var cfg = try Config.parseArgs(std.testing.allocator, &args);
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expectEqual(Subcommand.soak, cfg.subcommand);
    try std.testing.expectEqual(@as(usize, 5000), cfg.connections);
    try std.testing.expectEqual(@as(f64, 1800.0), cfg.duration_s);
    try std.testing.expectEqual(@as(f64, 10.0), cfg.interval_s.?);
}

test "cli: Config subcommand init and version" {
    const args_init = [_][]const u8{ "zlbench", "init", "-o", "test.toml" };
    var cfg_init = try Config.parseArgs(std.testing.allocator, &args_init);
    defer cfg_init.deinit(std.testing.allocator);
    try std.testing.expectEqual(Subcommand.init, cfg_init.subcommand);
    try std.testing.expectEqual(@as(usize, 2), cfg_init.sub_args.len);
    // cluster deploy 的可选位置参数是"本地二进制路径"，-C 绝不能混进去（评审实测踩到的坑）
    var cfg_dep = try Config.parseArgs(std.testing.allocator, &.{ "zlbench", "cluster", "deploy", "-C", "my.toml" });
    defer cfg_dep.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("my.toml", cfg_dep.config_file.?);
    try std.testing.expectEqual(@as(usize, 1), cfg_dep.sub_args.len);
    try std.testing.expectEqualStrings("deploy", cfg_dep.sub_args[0]);
    // -o/-f 这类子命令自有参数必须原样留着（init 依赖它们）
    var cfg_init2 = try Config.parseArgs(std.testing.allocator, &.{ "zlbench", "init", "-o", "x.toml", "-f", "-C", "y.toml" });
    defer cfg_init2.deinit(std.testing.allocator);
    // 只剩 "-o x.toml -f" 三个 token：-C 与它的值都被 parseArgs 摘走了
    try std.testing.expectEqual(@as(usize, 3), cfg_init2.sub_args.len);
    try std.testing.expectEqualStrings("-o", cfg_init2.sub_args[0]);
    try std.testing.expectEqualStrings("y.toml", cfg_init2.config_file.?);

    const args_ver = [_][]const u8{ "zlbench", "version" };
    var cfg_ver = try Config.parseArgs(std.testing.allocator, &args_ver);
    defer cfg_ver.deinit(std.testing.allocator);
    try std.testing.expectEqual(Subcommand.version, cfg_ver.subcommand);
}

test "cli: parseDuration supports h/d/us and bare seconds" {
    try std.testing.expectEqual(@as(f64, 3600.0), try Config.parseDuration("1h"));
    try std.testing.expectEqual(@as(f64, 86400.0), try Config.parseDuration("1d"));
    try std.testing.expectEqual(@as(f64, 90.0), try Config.parseDuration("1.5m"));
    try std.testing.expectEqual(@as(f64, 30.0), try Config.parseDuration("30"));
    try std.testing.expectApproxEqAbs(@as(f64, 0.000001), try Config.parseDuration("1us"), 1e-12);
}

test "cli: Config rejects zero connections" {
    const args = [_][]const u8{ "zlbench", "-c", "0", "http://127.0.0.1/" };
    try std.testing.expectError(error.InvalidArgument, Config.parseArgs(std.testing.allocator, &args));
}

test "cli: Config accepts --verify-tls with h3" {
    const args = [_][]const u8{ "zlbench", "--h3", "--verify-tls", "-d", "1s", "https://127.0.0.1/" };
    var cfg = try Config.parseArgs(std.testing.allocator, &args);
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expect(cfg.verify_tls);
}

test "cli: Config accepts --ca-file and --allow-mldsa for h3" {
    const args = [_][]const u8{ "zlbench", "--h3", "--verify-tls", "--ca-file", "pqc.pem", "--allow-mldsa", "-d", "1s", "https://127.0.0.1/" };
    var cfg = try Config.parseArgs(std.testing.allocator, &args);
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expect(cfg.verify_tls);
    try std.testing.expectEqualStrings("pqc.pem", cfg.ca_file.?);
    try std.testing.expect(cfg.allow_mldsa);
}

test "cli: Config requires ca-file and verify-tls for --allow-mldsa" {
    const no_ca = [_][]const u8{ "zlbench", "--h3", "--verify-tls", "--allow-mldsa", "-d", "1s", "https://127.0.0.1/" };
    try std.testing.expectError(error.InvalidArgument, Config.parseArgs(std.testing.allocator, &no_ca));
    const no_verify = [_][]const u8{ "zlbench", "--h3", "--ca-file", "pqc.pem", "--allow-mldsa", "-d", "1s", "https://127.0.0.1/" };
    try std.testing.expectError(error.InvalidArgument, Config.parseArgs(std.testing.allocator, &no_verify));
    const h2_ca = [_][]const u8{ "zlbench", "--h2", "--verify-tls", "--ca-file", "pqc.pem", "-d", "1s", "https://127.0.0.1/" };
    try std.testing.expectError(error.InvalidArgument, Config.parseArgs(std.testing.allocator, &h2_ca));
}

test "cli: Config accepts --crl-file with h3 mldsa ca" {
    const args = [_][]const u8{ "zlbench", "--h3", "--verify-tls", "--ca-file", "pqc.pem", "--allow-mldsa", "--crl-file", "pqc.crl", "-d", "1s", "https://127.0.0.1/" };
    var cfg = try Config.parseArgs(std.testing.allocator, &args);
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("pqc.crl", cfg.crl_file.?);
}

test "cli: Config requires mldsa, verify-tls and ca-file for --crl-file" {
    const no_mldsa = [_][]const u8{ "zlbench", "--h3", "--verify-tls", "--ca-file", "pqc.pem", "--crl-file", "pqc.crl", "-d", "1s", "https://127.0.0.1/" };
    try std.testing.expectError(error.InvalidArgument, Config.parseArgs(std.testing.allocator, &no_mldsa));
    const h2_crl = [_][]const u8{ "zlbench", "--h2", "--verify-tls", "--ca-file", "pqc.pem", "--allow-mldsa", "--crl-file", "pqc.crl", "-d", "1s", "https://127.0.0.1/" };
    try std.testing.expectError(error.InvalidArgument, Config.parseArgs(std.testing.allocator, &h2_crl));
}

test "cli: Config accepts --warmup" {
    const args = [_][]const u8{ "zlbench", "--warmup", "2s", "-d", "10s", "http://127.0.0.1/" };
    var cfg = try Config.parseArgs(std.testing.allocator, &args);
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(f64, 2.0), cfg.warmup_s);
}

test "cli: Config accepts --cpu-offset" {
    const args = [_][]const u8{ "zlbench", "--cpu-offset", "4", "-d", "10s", "http://127.0.0.1/" };
    var cfg = try Config.parseArgs(std.testing.allocator, &args);
    defer cfg.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), cfg.cpu_offset);
}

test "cli: Config accepts -H, -X, and --data" {
    const args = [_][]const u8{
        "zlbench",
        "-X",
        "POST",
        "-H",
        "Authorization: Bearer test-token",
        "-H",
        "Content-Type: application/json",
        "--data",
        "{\"msg\":\"hello\"}",
        "-d",
        "5s",
        "http://127.0.0.1:8080/api",
    };
    var cfg = try Config.parseArgs(std.testing.allocator, &args);
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("POST", cfg.method);
    try std.testing.expectEqual(@as(usize, 2), cfg.headers.len);
    try std.testing.expectEqualStrings("Authorization: Bearer test-token", cfg.headers[0]);
    try std.testing.expectEqualStrings("Content-Type: application/json", cfg.headers[1]);
    try std.testing.expectEqualStrings("{\"msg\":\"hello\"}", cfg.data.?);
}
