const std = @import("std");
pub const toml = @import("toml.zig");

pub const TargetConfig = struct {
    url: []const u8 = "http://127.0.0.1:8080/",
    ip: ?[]const u8 = null,
    port: u16 = 8080,
    protocol: []const u8 = "auto",
    iface: []const u8 = "ens16f1",
    ports: []const u16 = &.{8080},
};

pub const Generator = struct {
    ip: []const u8 = "",
    vips: []const []const u8 = &.{},
};

pub const Endpoint = struct {
    ssh_host: []const u8,
    bind_ip: []const u8,
    local: bool = false,

    pub fn matchesSelection(self: Endpoint, selection: []const u8) bool {
        const prefix = "endpoint:";
        if (std.mem.startsWith(u8, selection, prefix)) {
            if (self.local) return false;
            const key = selection[prefix.len..];
            if (!std.mem.startsWith(u8, key, self.ssh_host)) return false;
            const suffix = key[self.ssh_host.len..];
            return suffix.len > 0 and suffix[0] == '@' and std.mem.eql(u8, suffix[1..], self.bind_ip);
        }
        return std.mem.eql(u8, self.ssh_host, selection);
    }
};

pub const ClusterConfig = struct {
    bind_ip: ?[]const u8 = null,
    hosts: []const []const u8 = &.{},
    ssh_user: []const u8 = "root",
    remote_bin: []const u8 = "/usr/local/bin/zlbench",
    generators: []const Generator = &.{},
    // P1-5: Agent 模式——通过 HTTP RPC 分发任务到常驻 Agent，而非 SSH
    use_agent_mode: bool = false,
    agent_port: u16 = 9091,
    /// 分发前远端构建 sha 一致性门（fail-closed）；仅开发机自证场景可关
    sha_check: bool = true,
    /// ssh StrictHostKeyChecking: no | accept-new | yes | strict；未知值回落 no
    host_key_policy: []const u8 = "no",

    pub fn getEndpoints(self: *const ClusterConfig, allocator: std.mem.Allocator) ![]Endpoint {
        var list: std.ArrayListUnmanaged(Endpoint) = .empty;
        errdefer list.deinit(allocator);

        if (self.generators.len > 0) {
            for (self.generators) |gen| {
                if (gen.ip.len > 0) {
                    try list.append(allocator, Endpoint{
                        .ssh_host = gen.ip,
                        .bind_ip = gen.ip,
                    });
                }
                for (gen.vips) |vip| {
                    if (vip.len > 0) {
                        try list.append(allocator, Endpoint{
                            .ssh_host = gen.ip,
                            .bind_ip = vip,
                        });
                    }
                }
            }
        } else if (self.hosts.len > 0) {
            for (self.hosts) |h| {
                if (h.len > 0) {
                    try list.append(allocator, Endpoint{
                        .ssh_host = h,
                        .bind_ip = h,
                    });
                }
            }
        } else {
            try list.append(allocator, Endpoint{
                .ssh_host = "127.0.0.1",
                .bind_ip = self.bind_ip orelse "",
            });
        }

        return list.toOwnedSlice(allocator);
    }

    /// 按主机名或 endpoint:<ssh_host>@<bind_ip> 筛选端点。
    /// selected_nodes 为 null 或空时返回全部端点（等同于 getEndpoints）。
    pub fn getEndpointsFiltered(self: *const ClusterConfig, allocator: std.mem.Allocator, selected_nodes: ?[]const []const u8) ![]Endpoint {
        const all = try self.getEndpoints(allocator);
        if (selected_nodes == null or selected_nodes.?.len == 0) return all;
        defer allocator.free(all);
        const filter = selected_nodes.?;

        var filtered: std.ArrayListUnmanaged(Endpoint) = .empty;
        errdefer filtered.deinit(allocator);
        for (filter) |node_ip| {
            if (std.mem.eql(u8, node_ip, "local")) {
                try filtered.append(allocator, .{ .ssh_host = "local", .bind_ip = "127.0.0.1", .local = true });
                break;
            }
        }
        for (all) |ep| {
            for (filter) |node_ip| {
                if (ep.matchesSelection(node_ip)) {
                    try filtered.append(allocator, ep);
                    break;
                }
            }
        }
        return filtered.toOwnedSlice(allocator);
    }
};

pub const LadderConfig = struct {
    gradients: []const usize = &.{ 5000, 10000, 20000, 30000, 50000 },
    duration_s: f64 = 15.0,
    cooldown_s: f64 = 5.0,
    threads: usize = 4,
    streams: usize = 1,
    /// 每档重复次数。单次采样无法区分"真实拐点"与一次性抖动，
    /// repeat>1 时报告区间统计（min/max/stddev/95% CI）而不是单点值。
    /// 默认 3：单次运行无法区分"真实扩容收益"与"抖动"，拐点判定也无从谈起。
    repeat: usize = 3,
    /// SLA 失败后是否停止后续档位：默认停止（fail-fast 保护被测系统）。
    stop_on_fail: bool = true,
};

pub const SoakConfig = struct {
    duration_s: f64 = 3600.0,
    interval_s: f64 = 60.0,
    concurrency: usize = 10000,
    cooldown_s: f64 = 10.0,
    /// 允许的最大 RSS 漂移百分比（相对首个采样窗口）。
    /// 0 = 只报告不门禁；>0 时超限判 FAIL，用于抓长稳内存泄漏。
    max_rss_growth_pct: f64 = 0.0,
    endpoint_min_qps: f64 = 0.0,
};

pub const SlaConfig = struct {
    min_qps: f64 = 100.0,
    max_p99_ms: f64 = 1000.0,
    max_error_rate: f64 = 1.0, // 允许的最大错误率百分比，如 1.0%
};

pub const BaselineConfig = struct {
    file: []const u8 = "baseline.json",
    qps_regression_pct: f64 = 5.0,
    p99_regression_pct: f64 = 20.0,
    max_error_rate_pct: f64 = 1.0,
};

pub const AdaptiveConfig = struct {
    init_concurrency: usize = 100,
    max_concurrency: usize = 20000,
    step_duration_s: f64 = 2.0,
    cooldown_s: f64 = 1.0,
    backoff_ratio: f64 = 0.75,
    max_p99_ms: f64 = 50.0,
    circuit_breaker_error_rate: f64 = 2.0,
    /// 搜索步数上限（防止异常目标导致无限阶梯）。
    max_steps: usize = 15,
};

pub const ZlbenchConfig = struct {
    target: TargetConfig = .{},
    cluster: ClusterConfig = .{},
    ladder: LadderConfig = .{},
    soak: SoakConfig = .{},
    sla: SlaConfig = .{},
    baseline: BaselineConfig = .{},
    adaptive: AdaptiveConfig = .{},

    allocator: std.mem.Allocator,
    doc: ?toml.Document = null,
    owned_ports: ?[]u16 = null,
    owned_gradients: ?[]usize = null,
    owned_generators: ?[]Generator = null,

    pub fn deinit(self: *ZlbenchConfig) void {
        if (self.owned_ports) |p| self.allocator.free(p);
        if (self.owned_gradients) |g| self.allocator.free(g);
        if (self.owned_generators) |g| self.allocator.free(g);
        if (self.doc) |*d| d.deinit();
    }

    /// 从文件加载 zlbench.toml 配置
    pub fn loadFromFile(allocator: std.mem.Allocator, file_path: []const u8) !ZlbenchConfig {
        const io = std.Io.Threaded.global_single_threaded.io();
        const content = try std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(1024 * 1024));
        defer allocator.free(content);

        return parseContent(allocator, content);
    }

    /// 尝试从默认路径 "zlbench.toml" 加载，若不存在则回退至默认配置
    pub fn loadDefaultOrFile(allocator: std.mem.Allocator, opt_path: ?[]const u8) !ZlbenchConfig {
        if (opt_path) |p| {
            return loadFromFile(allocator, p);
        }
        const io = std.Io.Threaded.global_single_threaded.io();
        if (std.Io.Dir.cwd().statFile(io, "zlbench.toml", .{})) |_| {
            return loadFromFile(allocator, "zlbench.toml");
        } else |_| {
            return ZlbenchConfig{ .allocator = allocator };
        }
    }

    pub fn parseContent(allocator: std.mem.Allocator, content: []const u8) !ZlbenchConfig {
        var doc = try toml.parse(allocator, content);
        errdefer doc.deinit();

        var cfg = ZlbenchConfig{
            .allocator = allocator,
            .doc = doc,
        };

        // [target]
        if (doc.getString("target", "url")) |u| cfg.target.url = u;
        if (doc.getString("target", "ip")) |ip| cfg.target.ip = ip;
        if (doc.getInt("target", "port")) |p| {
            if (p < 1 or p > 65535) return error.InvalidPort;
            cfg.target.port = @intCast(p);
        }
        if (doc.getString("target", "protocol")) |proto| cfg.target.protocol = proto;
        if (doc.getString("target", "iface")) |iface| cfg.target.iface = iface;
        if (doc.getIntArray("target", "ports")) |arr| {
            const ports = try allocator.alloc(u16, arr.len);
            for (arr, 0..) |p, idx| {
                if (p < 1 or p > 65535) return error.InvalidPort;
                ports[idx] = @intCast(p);
            }
            cfg.owned_ports = ports;
            cfg.target.ports = ports;
        }

        // [cluster]
        if (doc.getString("cluster", "bind_ip")) |bip| cfg.cluster.bind_ip = bip;
        if (doc.getStringArray("cluster", "hosts")) |hosts| cfg.cluster.hosts = hosts;
        if (doc.getString("cluster", "ssh_user")) |u| cfg.cluster.ssh_user = u;
        if (doc.getString("cluster", "remote_bin")) |b| cfg.cluster.remote_bin = b;
        // P1-5: Agent 模式配置
        if (doc.getBool("cluster", "agent_mode")) |am| cfg.cluster.use_agent_mode = am;
        if (doc.getInt("cluster", "agent_port")) |ap| {
            if (ap < 1 or ap > 65535) return error.InvalidPort;
            cfg.cluster.agent_port = @intCast(ap);
        }
        if (doc.getBool("cluster", "sha_check")) |v| cfg.cluster.sha_check = v;
        if (doc.getString("cluster", "host_key_policy")) |v| cfg.cluster.host_key_policy = v;

        // [[cluster.generators]]
        var gens_list: std.ArrayListUnmanaged(Generator) = .empty;
        errdefer gens_list.deinit(allocator);

        var g_idx: usize = 0;
        while (true) : (g_idx += 1) {
            var g_sec_buf: [128]u8 = undefined;
            const g_sec = std.fmt.bufPrint(&g_sec_buf, "cluster.generators.{d}", .{g_idx}) catch break;
            const g_tbl = doc.getTable(g_sec) orelse break;
            var gen = Generator{};
            if (g_tbl.getString("ip")) |ip| gen.ip = ip;
            if (g_tbl.getStringArray("vips")) |vips| gen.vips = vips;
            try gens_list.append(allocator, gen);
        }
        if (gens_list.items.len > 0) {
            const owned_g = try gens_list.toOwnedSlice(allocator);
            cfg.owned_generators = owned_g;
            cfg.cluster.generators = owned_g;
        }

        // [ladder]
        if (doc.getIntArray("ladder", "gradients")) |arr| {
            const grads = try allocator.alloc(usize, arr.len);
            for (arr, 0..) |g, idx| {
                if (g <= 0) return error.InvalidGradient;
                grads[idx] = @intCast(g);
            }
            cfg.owned_gradients = grads;
            cfg.ladder.gradients = grads;
        }
        if (doc.getFloat("ladder", "duration_s")) |d| cfg.ladder.duration_s = d;
        if (doc.getFloat("ladder", "cooldown_s")) |c| cfg.ladder.cooldown_s = c;
        if (doc.getInt("ladder", "threads")) |t| {
            if (t <= 0) return error.InvalidThreadCount;
            cfg.ladder.threads = @intCast(t);
        }
        if (doc.getInt("ladder", "streams")) |s| {
            if (s <= 0) return error.InvalidStreamCount;
            cfg.ladder.streams = @intCast(s);
        }
        if (doc.getInt("ladder", "repeat")) |r| cfg.ladder.repeat = @max(1, @as(usize, @intCast(@max(1, r))));
        if (doc.getBool("ladder", "stop_on_fail")) |v| cfg.ladder.stop_on_fail = v;

        // [soak]
        if (doc.getFloat("soak", "duration_s")) |d| cfg.soak.duration_s = d;
        if (doc.getFloat("soak", "interval_s")) |i| cfg.soak.interval_s = i;
        if (doc.getInt("soak", "concurrency")) |c| {
            if (c <= 0) return error.InvalidConcurrency;
            cfg.soak.concurrency = @intCast(c);
        }
        if (doc.getFloat("soak", "cooldown_s")) |cd| cfg.soak.cooldown_s = cd;
        if (doc.getFloat("soak", "max_rss_growth_pct")) |g| cfg.soak.max_rss_growth_pct = g;

        if (doc.getFloat("soak", "endpoint_min_qps")) |q| cfg.soak.endpoint_min_qps = q;

        // [sla]
        if (doc.getFloat("sla", "min_qps")) |q| cfg.sla.min_qps = q;
        if (doc.getFloat("sla", "max_p99_ms")) |p| cfg.sla.max_p99_ms = p;
        if (doc.getFloat("sla", "max_error_rate")) |e| cfg.sla.max_error_rate = e;

        // [baseline]
        if (doc.getString("baseline", "file")) |f| cfg.baseline.file = f;
        if (doc.getFloat("baseline", "qps_regression_pct")) |q| cfg.baseline.qps_regression_pct = q;
        if (doc.getFloat("baseline", "p99_regression_pct")) |p| cfg.baseline.p99_regression_pct = p;
        if (doc.getFloat("baseline", "max_error_rate_pct")) |e| cfg.baseline.max_error_rate_pct = e;

        // [adaptive]
        if (doc.getInt("adaptive", "init_concurrency")) |c| cfg.adaptive.init_concurrency = @intCast(c);
        if (doc.getInt("adaptive", "max_concurrency")) |c| cfg.adaptive.max_concurrency = @intCast(c);
        if (doc.getFloat("adaptive", "step_duration_s")) |d| cfg.adaptive.step_duration_s = d;
        if (doc.getFloat("adaptive", "cooldown_s")) |c| cfg.adaptive.cooldown_s = c;
        if (doc.getFloat("adaptive", "backoff_ratio")) |b| cfg.adaptive.backoff_ratio = b;
        if (doc.getFloat("adaptive", "max_p99_ms")) |p| cfg.adaptive.max_p99_ms = p;
        if (doc.getFloat("adaptive", "circuit_breaker_error_rate")) |e| cfg.adaptive.circuit_breaker_error_rate = e;
        if (doc.getInt("adaptive", "max_steps")) |m| cfg.adaptive.max_steps = @max(1, @as(usize, @intCast(m)));

        return cfg;
    }

    /// 生成标准注释齐全的 zlbench.toml 模板字符串
    pub fn template() []const u8 {
        return
        \\# =============================================================================
        \\# zlbench.toml — ZLBench 商业级高并发压测统一配置文件
        \\#
        \\# 演进自原 benchmark.env，支持多场景声明式配置：
        \\#   - 单机与集群目标配置 ([target] & [cluster])
        \\#   - 极限阶梯扫描配置 ([ladder])
        \\#   - 稳定性浸泡长稳配置 ([soak])
        \\#   - 服务质量门禁与基线对比 ([sla] & [baseline])
        \\# =============================================================================
        \\
        \\[target]
        \\# 被测服务完整访问 URL
        \\url = "http://192.168.2.148:8080/"
        \\# 被测目标主机 IP 与基础端口
        \\ip = "192.168.2.148"
        \\port = 8080
        \\# 协议选择: "h1" (HTTP/1.1), "h2" (HTTP/2), "h3" (HTTP/3), "auto"
        \\protocol = "auto"
        \\# 压测机侧网卡名（多 IP 打流/绑定源地址时使用，可省略）
        \\iface = "ens16f1"
        \\# 多端口分流压测时的目标端口列表
        \\ports = [8080, 8081, 8082, 8083]
        \\
        \\[cluster]
        \\# 控制机发起管理或打流时绑定的源网卡 IP
        \\bind_ip = "192.168.2.149"
        \\# 集群发压节点列表
        \\hosts = ["192.168.2.31", "192.168.2.32"]
        \\
        \\# 发压机节点与 VIP 源地址配置 (分布式 6-IP 打流)
        \\[[cluster.generators]]
        \\ip = "192.168.2.31"
        \\vips = ["192.168.2.34", "192.168.2.35"]
        \\
        \\[[cluster.generators]]
        \\ip = "192.168.2.32"
        \\vips = ["192.168.2.36", "192.168.2.37"]
        \\
        \\[ladder]
        \\# 自动化阶梯扫描并发梯度（逐步打满）
        \\gradients = [5000, 10000, 20000, 30000, 50000]
        \\# 每档持续压测时长（秒）
        \\duration_s = 15.0
        \\# 梯度间冷却恢复时长（秒）
        \\cooldown_s = 5.0
        \\# 每发压实例线程数
        \\threads = 4
        \\# 多路复用流并发数 (H2/H3 生效)
        \\streams = 10
        \\# 每档重复次数（>1 时输出 min/max/stddev 区间统计）
        \\repeat = 3
        \\# SLA 失败后是否停止更高档位（fail-fast 保护被测系统）
        \\stop_on_fail = true
        \\
        \\[soak]
        \\# 长稳压测总时长（秒，默认 1 小时）
        \\duration_s = 3600.0
        \\# 指标采集采样周期（秒）
        \\interval_s = 60.0
        \\# 长稳并发连接数
        \\concurrency = 10000
        \\# 阶段冷却时长（秒）
        \\cooldown_s = 10.0
        \\# 允许的最大 RSS 漂移百分比（0 = 只报告不门禁）
        \\max_rss_growth_pct = 0.0
        \\# WebUI 长稳单端点最低 QPS（0 = 关闭）
        \\endpoint_min_qps = 0.0
        \\
        \\[sla]
        \\# 门禁通过最低期望 QPS
        \\min_qps = 100.0
        \\# 门禁通过允许最高 P99 延迟（毫秒）
        \\max_p99_ms = 1000.0
        \\# 允许最高错误率百分比（1.0 即 1%）
        \\max_error_rate = 1.0
        \\
        \\[baseline]
        \\# 历史基线基准文件路径
        \\file = "baseline.json"
        \\# 允许最大 QPS 性能衰退百分比
        \\qps_regression_pct = 5.0
        \\# 允许最大 P99 延迟恶化百分比
        \\p99_regression_pct = 20.0
        \\# 允许最大错误率上限
        \\max_error_rate_pct = 1.0
        \\
        ;
    }
};

test "config: config parse from string" {
    const allocator = std.testing.allocator;
    var cfg = try ZlbenchConfig.parseContent(allocator, ZlbenchConfig.template());
    defer cfg.deinit();

    try std.testing.expectEqualStrings("http://192.168.2.148:8080/", cfg.target.url);
    try std.testing.expectEqual(@as(u16, 8080), cfg.target.port);
    try std.testing.expectEqual(@as(usize, 5), cfg.ladder.gradients.len);
    try std.testing.expectEqual(@as(usize, 5000), cfg.ladder.gradients[0]);
    try std.testing.expectEqual(@as(usize, 50000), cfg.ladder.gradients[4]);
    try std.testing.expectEqual(@as(f64, 15.0), cfg.ladder.duration_s);
    try std.testing.expectEqual(@as(f64, 3600.0), cfg.soak.duration_s);
    try std.testing.expectEqual(@as(f64, 1000.0), cfg.sla.max_p99_ms);

    // Verify cluster generators & endpoints
    try std.testing.expectEqual(@as(usize, 2), cfg.cluster.generators.len);
    try std.testing.expectEqualStrings("192.168.2.31", cfg.cluster.generators[0].ip);
    try std.testing.expectEqualStrings("192.168.2.32", cfg.cluster.generators[1].ip);

    const endpoints = try cfg.cluster.getEndpoints(allocator);
    defer allocator.free(endpoints);
    try std.testing.expectEqual(@as(usize, 6), endpoints.len);
    try std.testing.expectEqualStrings("192.168.2.31", endpoints[0].bind_ip);
    try std.testing.expectEqualStrings("192.168.2.34", endpoints[1].bind_ip);
    try std.testing.expectEqualStrings("192.168.2.35", endpoints[2].bind_ip);
    try std.testing.expectEqualStrings("192.168.2.32", endpoints[3].bind_ip);
    try std.testing.expectEqualStrings("192.168.2.36", endpoints[4].bind_ip);
    try std.testing.expectEqualStrings("192.168.2.37", endpoints[5].bind_ip);
}

test "config: local userspace generator is opt-in in filtered endpoints" {
    const allocator = std.testing.allocator;
    const cluster = ClusterConfig{ .hosts = &.{"192.0.2.10"} };
    const defaults = try cluster.getEndpoints(allocator);
    defer allocator.free(defaults);
    try std.testing.expectEqual(@as(usize, 1), defaults.len);
    try std.testing.expect(!defaults[0].local);

    const selected = [_][]const u8{"local"};
    const local = try cluster.getEndpointsFiltered(allocator, &selected);
    defer allocator.free(local);
    try std.testing.expectEqual(@as(usize, 1), local.len);
    try std.testing.expect(local[0].local);
    try std.testing.expectEqualStrings("local", local[0].ssh_host);
}

test "config: endpoint selection isolates one VIP and preserves host selection" {
    const allocator = std.testing.allocator;
    const cluster = ClusterConfig{ .generators = &.{
        .{ .ip = "2001:db8::1", .vips = &.{"2001:db8::2"} },
        .{ .ip = "2001:db8::3" },
    } };
    const exact = try cluster.getEndpointsFiltered(allocator, &.{"endpoint:2001:db8::1@2001:db8::2"});
    defer allocator.free(exact);
    try std.testing.expectEqual(@as(usize, 1), exact.len);
    try std.testing.expectEqualStrings("2001:db8::2", exact[0].bind_ip);

    const host = try cluster.getEndpointsFiltered(allocator, &.{ "2001:db8::1", "endpoint:2001:db8::1@2001:db8::2" });
    defer allocator.free(host);
    try std.testing.expectEqual(@as(usize, 2), host.len);
}
