//! CLI 公共定义与辅助：配置/版本/地址解析等运行期入口。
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
        // 可选子命令按构建开关裁剪：关闭后不再被识别，避免落到入口分派时才发现缺失。
        if (std.mem.eql(u8, s, "cluster")) return if (build_options.orchestrator) .cluster else null;
        if (std.mem.eql(u8, s, "capacity")) return .capacity;
        if (std.mem.eql(u8, s, "doctor")) return .doctor;
        if (std.mem.eql(u8, s, "chaos")) return .chaos;
        if (std.mem.eql(u8, s, "report")) return .report;
        if (std.mem.eql(u8, s, "adaptive")) return .adaptive;
        if (std.mem.eql(u8, s, "ui") or std.mem.eql(u8, s, "web")) return if (build_options.webui) .ui else null;
        if (std.mem.eql(u8, s, "agent")) return if (build_options.agent) .agent else null;
        // P3-15: 事务链
        if (std.mem.eql(u8, s, "transaction")) return .transaction;
        if (std.mem.eql(u8, s, "tx")) return .transaction;
        if (std.mem.eql(u8, s, "init")) return .init;
        if (std.mem.eql(u8, s, "version") or std.mem.eql(u8, s, "--version") or std.mem.eql(u8, s, "-v")) return .version;
        if (std.mem.eql(u8, s, "help") or std.mem.eql(u8, s, "--help") or std.mem.eql(u8, s, "-h")) return .help;
        return null;
    }
};

const cli_parse = @import("cli_parse.zig");
const cli_args = @import("cli_args.zig");
pub const ParsedUrl = cli_parse.ParsedUrl;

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
    /// P7 D7.1 产物索引 manifest 路径（JSON）。
    artifact_index_output: ?[]const u8 = null,
    /// P7 D7.1 服务端 mgmt UDS 采样路径（查询 show app-runtime-json）。
    server_mgmt_socket: ?[]const u8 = null,
    /// 服务端采样原始 JSON 输出文件。
    server_stats_output: ?[]const u8 = null,
    /// 服务端逐秒采样 JSONL 输出文件。
    server_timeseries_output: ?[]const u8 = null,
    /// P7 D7.1 客户端逐秒窗口与服务端采样 JSONL 配对输出（JSONL）。
    pair_output: ?[]const u8 = null,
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

    // agent 参数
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
        return cli_args.parse(Config, Subcommand, Protocol, ParsedUrl, ZLBENCH_VERSION, allocator, args);
    }

    pub fn parseGradients(allocator: std.mem.Allocator, s: []const u8) ![]usize {
        return cli_parse.parseGradients(allocator, s);
    }

    pub fn parseDuration(s: []const u8) !f64 {
        return cli_parse.parseDuration(s);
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
    if (comptime build_options.orchestrator) {
        var cfg_dep = try Config.parseArgs(std.testing.allocator, &.{ "zlbench", "cluster", "deploy", "-C", "my.toml" });
        defer cfg_dep.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("my.toml", cfg_dep.config_file.?);
        try std.testing.expectEqual(@as(usize, 1), cfg_dep.sub_args.len);
        try std.testing.expectEqualStrings("deploy", cfg_dep.sub_args[0]);
    }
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
