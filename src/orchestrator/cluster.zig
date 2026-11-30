const std = @import("std");
pub const cli = @import("../cli.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const time = @import("../stats/time.zig");
pub const ddsketch = @import("../stats/ddsketch.zig");
pub const config_mod = @import("../config/config.zig");
pub const address = @import("../proto/address.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
pub const Endpoint = config_mod.Endpoint;
const build_options = @import("build_options");
const http_request = @import("../proto/http_request.zig");
const remote_exec = @import("remote_exec.zig");
const timeseries = @import("../report/timeseries.zig");
const signals = @import("../signals.zig");
const runner = @import("../scenarios/runner.zig");
const saturation = @import("../stats/saturation.zig");

/// 生成 P3-1 报告用的发压节点描述：单机返回 "local"，分布式返回去重后的
/// 逗号分隔 ssh_host 列表（同一主机的多个 VIP 只记一次）。
/// 成功时返回值由调用方 free；失败返回 error，调用方退化为 "local"。
pub fn nodesDescription(allocator: std.mem.Allocator, cfg: *const ZlbenchConfig) ![]const u8 {
    const eps = try cfg.cluster.getEndpoints(allocator);
    defer allocator.free(eps);
    var list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer list.deinit(allocator);
    for (eps) |ep| {
        if (ep.ssh_host.len == 0) continue;
        if (list.items.len > 0 and std.mem.indexOf(u8, list.items, ep.ssh_host) != null) continue;
        if (list.items.len > 0) try list.append(allocator, ',');
        try list.appendSlice(allocator, ep.ssh_host);
    }
    if (list.items.len == 0) {
        list.deinit(allocator);
        return allocator.dupe(u8, "local");
    }
    return list.toOwnedSlice(allocator);
}

/// 判断 `ip -o addr show` 输出中是否真的存在该地址。
/// 必须比较解析后的二进制地址：字符串子串会把 `10.0.0.1` 误判为已绑定
/// （实际只绑了 `10.0.0.10`），也会因 IPv6 压缩/展开写法不同而漏判。
fn hasAddress(output: []const u8, addr_text: []const u8) bool {
    const want = address.parseIpLiteral(addr_text, 0) orelse
        return std.mem.indexOf(u8, output, addr_text) != null; // 非字面量（主机名等）回退字符串匹配
    var it = std.mem.tokenizeAny(u8, output, " \t\r\n");
    while (it.next()) |tok| {
        const slash = std.mem.indexOfScalar(u8, tok, '/') orelse continue; // 只认 a.b.c.d/len 形式
        const cand = address.parseIpLiteral(tok[0..slash], 0) orelse continue;
        if (cand.family() != want.family()) continue;
        if (cand.family() == address.c.AF_INET) {
            const a: *const address.c.sockaddr_in = @ptrCast(&cand.sa);
            const b: *const address.c.sockaddr_in = @ptrCast(&want.sa);
            if (std.mem.eql(u8, std.mem.asBytes(&a.sin_addr), std.mem.asBytes(&b.sin_addr))) return true;
        } else {
            const a: *const address.c.sockaddr_in6 = @ptrCast(&cand.sa);
            const b: *const address.c.sockaddr_in6 = @ptrCast(&want.sa);
            if (std.mem.eql(u8, std.mem.asBytes(&a.sin6_addr), std.mem.asBytes(&b.sin6_addr))) return true;
        }
    }
    return false;
}

test "cluster: hasAddress compares binary addresses, not substrings" {
    const out =
        \\2: eth0    inet 10.0.0.10/24 brd 10.0.0.255 scope global eth0
        \\2: eth0    inet 10.0.0.11/32 scope global eth0
        \\3: eth1    inet6 2001:db8::1/64 scope global
        \\
    ;
    try std.testing.expect(!hasAddress(out, "10.0.0.1")); // 子串误判回归
    try std.testing.expect(hasAddress(out, "10.0.0.10"));
    try std.testing.expect(hasAddress(out, "10.0.0.11"));
    try std.testing.expect(!hasAddress(out, "10.0.0.12"));
    try std.testing.expect(hasAddress(out, "2001:db8::1"));
    try std.testing.expect(hasAddress(out, "2001:0db8:0000:0000:0000:0000:0000:0001")); // 展开写法等价
    try std.testing.expect(!hasAddress(out, "2001:db8::2"));
    try std.testing.expect(!hasAddress(out, "::1"));
}

pub const NodeResult = struct {
    generator: ?metrics.GeneratorMetrics = null,
    worker_cpu_ids: ?[]?u16 = null,
    endpoint: Endpoint,
    conns: usize,
    success: bool,
    qps: f64 = 0.0,
    mb_s: f64 = 0.0,
    duration_s: f64 = 0.0,
    drain_duration_s: f64 = 0.0,
    requests_sent: u64 = 0,
    requests_completed: u64 = 0,
    requests_failed: u64 = 0,
    requests_aborted_at_stop: u64 = 0,
    requests_drained_completed: u64 = 0,
    requests_drained_failed: u64 = 0,
    requests_drained_non_2xx: u64 = 0,
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,
    // 远端直方图原始分布：桶必须参与合并，否则聚合分位只能落到 max_ns 兜底
    latency_count: u64 = 0,
    latency_sum_ns: u128 = 0,
    latency_min_ns: u64 = 0,
    latency_max_ns: u64 = 0,
    latency_buckets: ?[]const u8 = null,
    failure_latency: ?metrics.LatencyHistogram = .{},
    /// 远端自报的 valid；聚合阶段与本地守恒检查取 AND
    remote_valid: bool = false,
    /// 远端进程客户端资源采样。CPU 百分比为进程占用，100 表示占满一核。
    client_samples: u64 = 0,
    client_softnet_drops: ?u64 = null,
    client_cpu_pct_peak: f64 = 0.0,
    client_saturation: []const u8 = "unknown",
    status_2xx: u64 = 0,
    status_3xx: u64 = 0,
    status_4xx: u64 = 0,
    status_5xx: u64 = 0,
    status_other: u64 = 0,
    errors_connect: u64 = 0,
    errors_timeout: u64 = 0,
    errors_read_write: u64 = 0,
    p50_ms: f64 = 0.0,
    p90_ms: f64 = 0.0,
    p99_ms: f64 = 0.0,
    max_ms: f64 = 0.0,
    error_msg: ?[]const u8 = null,
};

/// URL 字符白名单校验（fail-closed）：只允许 URL 安全字符，杜绝 shell 元字符
/// （单引号可逃逸 '{s}' 包裹、$ ` ; | & 等）注入远端命令。
/// 传输/引号/诊断原语统一收口到 remote_exec（评审 P2-13）：cluster 与 capacity
/// 共用同一实现，避免"某条分发路径自己忘了转义/丢了 stderr"。此处保留原名做兼容转发。
pub const isSafeUrlForShell = remote_exec.isSafeUrlForShell;
pub const SshOpts = remote_exec.SshOpts;
pub const execSsh = remote_exec.execSsh;
const normalizeHostKeyPolicy = remote_exec.normalizeHostKeyPolicy;
const remoteDiagnostics = remote_exec.diagnostics;
const Argv = remote_exec.Argv;
const CommandSpec = remote_exec.CommandSpec;
const renderCommand = remote_exec.renderCommand;

/// 检查集群节点连通性、zlbench 版本与 VIP 绑定状态
pub fn runClusterStatus(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig) !void {
    std.debug.print("====================================================================================\n", .{});
    std.debug.print("ZLBench Cluster Topology & Health Matrix\n", .{});
    std.debug.print("====================================================================================\n", .{});
    // 第二列口径说明：它是"SSH 建连 + 远端命令执行"的整体耗时，不是网络 RTT。
    // 早期把它叫 RTT 会让人拿它去推断链路质量（同一条 SSH 会话复用/远端负载都会改变它），
    // 评审 P3-17 要求改成如实的名字。
    std.debug.print("{s:<16} | {s:<10} | {s:<20} | {s:<22} | {s:<8}\n", .{
        "Node Host",
        "SSH Probe",
        "zlbench Version",
        "Configured VIPs",
        "Status",
    });
    std.debug.print("------------------------------------------------------------------------------------\n", .{});

    var total_nodes: usize = 0;
    var ready_nodes: usize = 0;
    var total_vips: usize = 0;

    const hosts = if (zl_cfg.cluster.generators.len > 0) blk: {
        var h_list: std.ArrayListUnmanaged([]const u8) = .empty;
        for (zl_cfg.cluster.generators) |g| {
            if (g.ip.len > 0) try h_list.append(allocator, g.ip);
        }
        break :blk try h_list.toOwnedSlice(allocator);
    } else zl_cfg.cluster.hosts;
    defer if (zl_cfg.cluster.generators.len > 0) allocator.free(hosts);

    for (hosts) |host| {
        total_nodes += 1;
        const start_ns = time.nanoTimestamp();
        const res = execSsh(allocator, zl_cfg.cluster.bind_ip, host, "zlbench version && ip -o addr show", .{ .host_key_policy = zl_cfg.cluster.host_key_policy }) catch |err| {
            std.debug.print("SSH to {s} error: {}\n", .{ host, err });
            std.debug.print("{s:<16} | {s:<10} | {s:<20} | {s:<22} | {s:<8}\n", .{
                host,
                "TIMEOUT",
                "UNREACHABLE",
                "-",
                "FAILED",
            });
            continue;
        };
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        const elapsed_ms = @as(f64, @floatFromInt(time.nanoTimestamp() - start_ns)) / 1_000_000.0;
        var probe_buf: [32]u8 = undefined;
        const probe_str = std.fmt.bufPrint(&probe_buf, "{d:.1} ms", .{elapsed_ms}) catch "N/A";

        var is_ready = false;
        var ver_str: []const u8 = "UNKNOWN";
        if (std.mem.indexOf(u8, res.stdout, "zlbench v")) |v_idx| {
            const end_v = std.mem.indexOfScalar(u8, res.stdout[v_idx..], '\n') orelse res.stdout[v_idx..].len;
            ver_str = res.stdout[v_idx .. v_idx + end_v];
            is_ready = true;
        } else if (std.mem.indexOf(u8, res.stderr, "zlbench v")) |v_idx| {
            const end_v = std.mem.indexOfScalar(u8, res.stderr[v_idx..], '\n') orelse res.stderr[v_idx..].len;
            ver_str = res.stderr[v_idx .. v_idx + end_v];
            is_ready = true;
        }

        // 检查 VIP
        var vips_ok = true;
        var vip_count: usize = 1; // primary host IP
        for (zl_cfg.cluster.generators) |g| {
            if (std.mem.eql(u8, g.ip, host)) {
                for (g.vips) |vip| {
                    vip_count += 1;
                    if (!hasAddress(res.stdout, vip)) {
                        vips_ok = false;
                    }
                }
            }
        }
        total_vips += vip_count;

        var vip_buf: [64]u8 = undefined;
        const vip_str = std.fmt.bufPrint(&vip_buf, "{d} VIPs {s}", .{ vip_count, if (vips_ok) "(OK)" else "(MISSING)" }) catch "N/A";

        if (is_ready and vips_ok) ready_nodes += 1;

        std.debug.print("{s:<16} | {s:<10} | {s:<20} | {s:<22} | {s:<8}\n", .{
            host,
            probe_str,
            ver_str,
            vip_str,
            if (is_ready and vips_ok) "READY" else "NOT_READY",
        });
    }

    std.debug.print("====================================================================================\n", .{});
    std.debug.print("Cluster Summary: {d}/{d} Nodes Ready | {d} Total Active Source IPs\n", .{
        ready_nodes,
        total_nodes,
        total_vips,
    });
    std.debug.print("====================================================================================\n", .{});
}

/// 解析 64 字符 sha256 hex 串（大小写归一为小写）。
fn parseSha256Hex(text: []const u8) ?[64]u8 {
    if (text.len < 64) return null;
    var out: [64]u8 = undefined;
    for (0..64) |i| {
        const ch = text[i];
        if (!std.ascii.isHex(ch)) return null;
        out[i] = std.ascii.toLower(ch);
    }
    return out;
}

fn sha256OfLocal(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?[64]u8 {
    const res = std.process.run(allocator, io, .{
        .argv = &.{ "/usr/bin/sha256sum", path },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return null;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return null;
    return parseSha256Hex(res.stdout);
}

fn remoteSha256(allocator: std.mem.Allocator, bind_ip: ?[]const u8, host: []const u8) ?[64]u8 {
    const res = execSsh(allocator, bind_ip, host, "sha256sum /usr/local/bin/zlbench 2>/dev/null || echo MISSING", .{}) catch return null;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    return parseSha256Hex(res.stdout);
}

/// 同步本地二进制至集群发压机节点。
///
/// 必须做内容校验：`scp` 返回 0 不等于远端二进制正确（截断、残留旧版本、并发覆盖）。
/// 分布式汇总会把所有节点当成同一版本，版本不一致时整份报告没有任何意义，
/// 而"存在即跳过"式的分发恰恰最容易让门禁永久跑旧版本。
pub fn runClusterDeploy(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, opt_local_bin: ?[]const u8) !void {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const local_bin = opt_local_bin orelse blk: {
        if (std.Io.Dir.cwd().statFile(io, "./zig-out/bin/zlbench", .{})) |_| {
            break :blk "./zig-out/bin/zlbench";
        } else |_| {}
        if (std.Io.Dir.cwd().statFile(io, "/usr/local/bin/zlbench", .{})) |_| {
            break :blk "/usr/local/bin/zlbench";
        } else |_| {}
        std.debug.print("Error: cannot find compiled 'zlbench' binary to deploy. Run 'zig build -Doptimize=ReleaseFast' first.\n", .{});
        std.process.exit(1);
    };

    const hosts = if (zl_cfg.cluster.generators.len > 0) blk: {
        var h_list: std.ArrayListUnmanaged([]const u8) = .empty;
        for (zl_cfg.cluster.generators) |g| {
            if (g.ip.len > 0) try h_list.append(allocator, g.ip);
        }
        break :blk try h_list.toOwnedSlice(allocator);
    } else zl_cfg.cluster.hosts;
    defer if (zl_cfg.cluster.generators.len > 0) allocator.free(hosts);

    // 分发源必须是真实可读的文件。以前这里只打一句"算不出 sha256"的警告就继续 scp，
    // 结果参数误用（把选项当路径）表现成"远端 scp 报 usage"，真凶被掩盖成网络故障。
    _ = std.Io.Dir.cwd().statFile(io, local_bin, .{}) catch {
        std.debug.print("Error: 分发源不可读：'{s}'（cluster deploy 的可选参数是本地二进制路径）\n", .{local_bin});
        std.process.exit(1);
    };

    const local_hash: ?[64]u8 = sha256OfLocal(allocator, io, local_bin);
    if (local_hash == null) {
        std.debug.print("  [!] WARN: cannot compute local sha256; deploy cannot be content-verified\n", .{});
    }

    std.debug.print(">>> Deploying '{s}' to {d} cluster nodes...\n", .{ local_bin, hosts.len });

    var deployed: usize = 0;
    var up_to_date: usize = 0;
    var failed: usize = 0;

    for (hosts) |host| {
        // 1) 内容比对：一致则不传输（但"跳过"只针对传输，不针对校验）
        if (local_hash) |lh| {
            if (remoteSha256(allocator, zl_cfg.cluster.bind_ip, host)) |rh| {
                if (std.mem.eql(u8, &lh, &rh)) {
                    std.debug.print("  [=] {s}: already up to date (sha256 verified)\n", .{host});
                    up_to_date += 1;
                    continue;
                }
            }
        }

        // 2) 传输
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(allocator);

        try argv.append(allocator, "/usr/bin/scp");
        var b_buf: [64]u8 = undefined;
        if (zl_cfg.cluster.bind_ip) |bip| {
            if (bip.len > 0) {
                const b_arg = try std.fmt.bufPrint(&b_buf, "BindAddress={s}", .{bip});
                try argv.append(allocator, "-o");
                try argv.append(allocator, b_arg);
            }
        }
        try argv.append(allocator, "-o");
        try argv.append(allocator, "ConnectTimeout=10");
        try argv.append(allocator, "-o");
        try argv.append(allocator, "BatchMode=yes");
        try argv.append(allocator, "-o");
        try argv.append(allocator, "StrictHostKeyChecking=no");
        try argv.append(allocator, local_bin);

        var dest_buf: [128]u8 = undefined;
        const dest = try std.fmt.bufPrint(&dest_buf, "{s}:/usr/local/bin/zlbench", .{host});
        try argv.append(allocator, dest);

        const res = std.process.run(allocator, io, .{ .argv = argv.items }) catch |err| {
            std.debug.print("  [x] Failed to deploy to {s}: {}\n", .{ host, err });
            failed += 1;
            continue;
        };
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        if (res.term != .exited or res.term.exited != 0) {
            std.debug.print("  [x] SCP to {s} failed (term: {any}, stderr: {s})\n", .{ host, res.term, res.stderr });
            // scp 只会甩一句 "dest open \"...\": Failure"，不指出真凶。实测踩过两次：
            // ① 远端那份二进制正在被执行（ETXTBSY，最常见：远端还跑着 agent/ui）；
            // ② 目标目录不可写/只读挂载。这里把它们分开指出来，免得运维盲试。
            const err_low = if (res.stderr.len > 0) res.stderr else "";
            if (std.mem.indexOf(u8, err_low, "dest open") != null or
                std.mem.indexOf(u8, err_low, "Text file busy") != null)
            {
                std.debug.print("      提示：远端 '{s}' 写不进去。最可能是它正在被执行——先停掉远端 zlbench agent/ui 再重新 deploy；" ++
                    "其次排查目标目录可写性（只读挂载/权限）。\n", .{zl_cfg.cluster.remote_bin});
            } else if (std.mem.indexOf(u8, err_low, "Permission denied") != null or
                std.mem.indexOf(u8, err_low, "No space left") != null)
            {
                std.debug.print("      提示：远端账号无权写入目标路径，或磁盘已满（检查 remote_bin 路径与 df）。\n", .{});
            }
            failed += 1;
            continue;
        }

        // 3) 回读校验：拷贝成功不等于内容正确
        if (local_hash) |lh| {
            const rh = remoteSha256(allocator, zl_cfg.cluster.bind_ip, host) orelse {
                std.debug.print("  [x] {s}: copied but remote sha256 unavailable — refusing to trust deploy\n", .{host});
                failed += 1;
                continue;
            };
            if (!std.mem.eql(u8, &lh, &rh)) {
                std.debug.print("  [x] {s}: sha256 mismatch after copy (local != remote); deploy rejected\n", .{host});
                failed += 1;
                continue;
            }
            std.debug.print("  [+] {s}: deployed and content-verified (sha256 match)\n", .{host});
        } else {
            std.debug.print("  [+] {s}: deployed (unverified)\n", .{host});
        }
        deployed += 1;
    }

    std.debug.print("Deploy summary: {d} deployed, {d} up-to-date, {d} failed\n", .{ deployed, up_to_date, failed });
    if (failed > 0) return error.ClusterDeployFailed;
}

/// 分布式任务参数快照——SSH argv 与 Agent JSON 的**唯一真源**。
/// 任何新增 CLI 参数都必须加到这里；否则分布式路径会静默丢参数。
/// 历史缺陷正是如此：`--method/--data/--rate/--pipeline/--warmup` 没有转发，
/// 导致分布式 POST 静默降级为 GET、限速完全失效，而报告看起来一切正常。
const RemoteParams = struct {
    url: []const u8,
    conns: usize,
    threads: usize,
    streams: usize,
    duration_s: f64,
    warmup_s: f64,
    warmup_explicit: bool,
    timeout_s: f64,
    proto: []const u8,
    bind_ip: []const u8,
    method: []const u8,
    headers: []const []const u8,
    data: ?[]const u8,
    pipeline: usize,
    rate: u32,
    cpu_offset: usize,
    payload_size: usize,
    tolerate_errors: bool,
    show_latency: bool,
    verify_tls: bool,
    tcp_fast_open: bool,
    start_at_ns: u64,
    sock_buf_kb: u32,
    prefer_ipv6: bool,
    dns_resolver: cli.DnsResolver,
    seed: u64,

    fn from(cfg: cli.Config, bind_ip: []const u8, conns: usize, threads: usize, start_at_ns: u64) RemoteParams {
        return .{
            .url = cfg.raw_url,
            .conns = conns,
            .threads = threads,
            .streams = cfg.streams,
            .duration_s = cfg.duration_s,
            .warmup_s = cfg.warmup_s,
            .warmup_explicit = cfg.warmup_explicit,
            .timeout_s = cfg.timeout_s,
            .proto = @tagName(cfg.proto),
            .bind_ip = bind_ip,
            .method = cfg.method,
            .headers = cfg.headers,
            .data = cfg.data,
            .pipeline = cfg.pipeline,
            .rate = cfg.rate_limit,
            .cpu_offset = cfg.cpu_offset,
            .payload_size = cfg.payload_size,
            .tolerate_errors = cfg.tolerate_errors,
            .show_latency = cfg.show_latency,
            .verify_tls = cfg.verify_tls,
            .tcp_fast_open = cfg.tcp_fast_open,
            .start_at_ns = start_at_ns,
            .sock_buf_kb = cfg.sock_buf_kb,
            .prefer_ipv6 = cfg.prefer_ipv6,
            .dns_resolver = cfg.dns_resolver,
            .seed = cfg.seed,
        };
    }
};

pub const appendNum = remote_exec.appendNum;
pub const appendShellArg = remote_exec.appendShellArg;

fn appendJsonString(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try buf.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => {
                if (ch < 0x20) {
                    try appendNum(buf, allocator, "\\u{x:0>4}", .{ch});
                } else {
                    try buf.append(allocator, ch);
                }
            },
        }
    }
    try buf.append(allocator, '"');
}

fn appendJsonArg(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, first: *bool, s: []const u8) !void {
    if (!first.*) try buf.append(allocator, ',');
    first.* = false;
    try appendJsonString(buf, allocator, s);
}

/// 构造 SSH 远端命令行。外层 `timeout` 是必须的：sshd 挂死或远端卡住时
/// 编排线程才有界返回，否则 join 会永久阻塞、超时分支不 join 则泄漏线程。
fn buildRemoteCommand(allocator: std.mem.Allocator, p: RemoteParams, remote_bin: []const u8) ![]u8 {
    return buildRemoteCommandObserved(allocator, p, remote_bin, false);
}

fn buildRemoteCommandObserved(allocator: std.mem.Allocator, p: RemoteParams, remote_bin: []const u8, live: bool) ![]u8 {
    // 参数登记与引号渲染统一走 remote_exec.Argv：本函数只描述"发什么"，不碰引号。
    var argv = Argv.init(allocator);
    defer argv.deinit();

    try argv.add("-c");
    try argv.addFmt("{d}", .{p.conns});
    try argv.add("-t");
    try argv.addFmt("{d}", .{p.threads});
    try argv.add("-s");
    try argv.addFmt("{d}", .{p.streams});
    try argv.add("-d");
    try argv.addFmt("{d:.3}s", .{p.duration_s});
    try argv.add("-p");
    try argv.add(p.proto);
    try argv.add("-b");
    try argv.add(p.bind_ip);
    if (p.warmup_explicit or p.warmup_s > 0.0) {
        try argv.add("--warmup");
        try argv.addFmt("{d:.3}s", .{p.warmup_s});
    }
    if (p.timeout_s != 10.0) {
        try argv.add("--timeout");
        try argv.addFmt("{d:.3}s", .{p.timeout_s});
    }
    if (p.method.len > 0) {
        try argv.add("--method");
        try argv.add(p.method);
    }
    for (p.headers) |h| {
        try argv.add("--header");
        try argv.add(h);
    }
    if (p.data) |d| {
        try argv.add("--data");
        try argv.add(d);
    }
    if (p.pipeline > 1) {
        try argv.add("--pipeline");
        try argv.addFmt("{d}", .{p.pipeline});
    }
    if (p.rate > 0) {
        try argv.add("--rate");
        try argv.addFmt("{d}", .{p.rate});
    }
    if (p.cpu_offset > 0) {
        try argv.add("--cpu-offset");
        try argv.addFmt("{d}", .{p.cpu_offset});
    }
    if (p.payload_size > 0) {
        try argv.add("--payload-size");
        try argv.addFmt("{d}", .{p.payload_size});
    }
    if (p.tolerate_errors) try argv.add("--tolerate-errors");
    if (p.show_latency) try argv.add("--latency");
    if (p.verify_tls) try argv.add("--verify-tls");
    if (p.tcp_fast_open) try argv.add("--tcp-fast-open");
    if (p.sock_buf_kb > 0) {
        try argv.add("--sock-buf");
        try argv.addFmt("{d}", .{p.sock_buf_kb});
    }
    if (p.start_at_ns > 0) {
        try argv.add("--start-at-ns");
        try argv.addFmt("{d}", .{p.start_at_ns});
    }
    if (p.prefer_ipv6) try argv.add("--ipv6");
    if (p.dns_resolver == .zlstack) {
        try argv.add("--dns-resolver");
        try argv.add("zlstack");
    }
    if (p.seed > 0) {
        try argv.add("--seed");
        try argv.addFmt("{d}", .{p.seed});
    }
    if (live) try argv.add("--live-stderr");
    try argv.add("--json");
    try argv.add(p.url);

    const hard_timeout_s: u64 = @intFromFloat(@ceil(p.duration_s + p.warmup_s + NODE_TIMEOUT_GRACE_S + 5.0));
    return renderCommand(allocator, .{
        .timeout_s = hard_timeout_s,
        .remote_bin = remote_bin,
        .subcmd = "run",
    }, &argv);
}

/// 构造 Agent dispatch body。基础字段显式给出，其余参数统一走 `extra_args`
/// 透传，Agent 侧只把数组追加进 argv —— 避免字段白名单化后再次漂移。
fn buildAgentBody(allocator: std.mem.Allocator, p: RemoteParams) ![]u8 {
    return buildAgentBodyObserved(allocator, p, false);
}

fn buildAgentBodyObserved(allocator: std.mem.Allocator, p: RemoteParams, live: bool) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    var tmp: [64]u8 = undefined;

    try buf.appendSlice(allocator, "{\"target_url\":");
    try appendJsonString(&buf, allocator, p.url);
    try appendNum(&buf, allocator, ",\"concurrency\":{d},\"threads\":{d},\"streams\":{d},\"duration_s\":{d:.3},\"proto\":", .{
        p.conns, p.threads, p.streams, p.duration_s,
    });
    try appendJsonString(&buf, allocator, p.proto);
    if (p.start_at_ns > 0) try appendNum(&buf, allocator, ",\"t0_ns\":{d}", .{p.start_at_ns});

    if (live) try buf.appendSlice(allocator, ",\"live_samples\":true");
    try buf.appendSlice(allocator, ",\"extra_args\":[");
    var first = true;
    if (p.bind_ip.len > 0) {
        try appendJsonArg(&buf, allocator, &first, "--bind");
        try appendJsonArg(&buf, allocator, &first, p.bind_ip);
    }
    if (p.warmup_explicit or p.warmup_s > 0.0) {
        try appendJsonArg(&buf, allocator, &first, "--warmup");
        try appendJsonArg(&buf, allocator, &first, std.fmt.bufPrint(&tmp, "{d:.3}s", .{p.warmup_s}) catch "0s");
    }
    if (p.timeout_s != 10.0) {
        try appendJsonArg(&buf, allocator, &first, "--timeout");
        try appendJsonArg(&buf, allocator, &first, std.fmt.bufPrint(&tmp, "{d:.3}s", .{p.timeout_s}) catch "10s");
    }
    if (p.method.len > 0) {
        try appendJsonArg(&buf, allocator, &first, "--method");
        try appendJsonArg(&buf, allocator, &first, p.method);
    }
    for (p.headers) |h| {
        try appendJsonArg(&buf, allocator, &first, "--header");
        try appendJsonArg(&buf, allocator, &first, h);
    }
    if (p.data) |d| {
        try appendJsonArg(&buf, allocator, &first, "--data");
        try appendJsonArg(&buf, allocator, &first, d);
    }
    if (p.pipeline > 1) {
        try appendJsonArg(&buf, allocator, &first, "--pipeline");
        try appendJsonArg(&buf, allocator, &first, std.fmt.bufPrint(&tmp, "{d}", .{p.pipeline}) catch "1");
    }
    if (p.rate > 0) {
        try appendJsonArg(&buf, allocator, &first, "--rate");
        try appendJsonArg(&buf, allocator, &first, std.fmt.bufPrint(&tmp, "{d}", .{p.rate}) catch "0");
    }
    if (p.cpu_offset > 0) {
        try appendJsonArg(&buf, allocator, &first, "--cpu-offset");
        try appendJsonArg(&buf, allocator, &first, std.fmt.bufPrint(&tmp, "{d}", .{p.cpu_offset}) catch "0");
    }
    if (p.payload_size > 0) {
        try appendJsonArg(&buf, allocator, &first, "--payload-size");
        try appendJsonArg(&buf, allocator, &first, std.fmt.bufPrint(&tmp, "{d}", .{p.payload_size}) catch "0");
    }
    if (p.tolerate_errors) try appendJsonArg(&buf, allocator, &first, "--tolerate-errors");
    if (p.show_latency) try appendJsonArg(&buf, allocator, &first, "--latency");
    if (p.verify_tls) try appendJsonArg(&buf, allocator, &first, "--verify-tls");
    if (p.tcp_fast_open) try appendJsonArg(&buf, allocator, &first, "--tcp-fast-open");
    if (p.sock_buf_kb > 0) {
        try appendJsonArg(&buf, allocator, &first, "--sock-buf");
        try appendJsonArg(&buf, allocator, &first, std.fmt.bufPrint(&tmp, "{d}", .{p.sock_buf_kb}) catch "0");
    }
    if (p.prefer_ipv6) try appendJsonArg(&buf, allocator, &first, "--ipv6");
    if (p.dns_resolver == .zlstack) {
        try appendJsonArg(&buf, allocator, &first, "--dns-resolver");
        try appendJsonArg(&buf, allocator, &first, "zlstack");
    }
    if (p.seed > 0) {
        try appendJsonArg(&buf, allocator, &first, "--seed");
        try appendJsonArg(&buf, allocator, &first, std.fmt.bufPrint(&tmp, "{d}", .{p.seed}) catch "0");
    }
    try buf.appendSlice(allocator, "]}");
    return buf.toOwnedSlice(allocator);
}

/// 节点级超时：默认为压测时长 + 60秒宽限期（SSH 连接 + 远程启动 + 结果收集）
const NODE_TIMEOUT_GRACE_S: f64 = 60.0;

/// 从 `zlbench version --json` 输出提取 git_sha（dupe 出所有权）；缺失/非法一律报错（fail-closed）。
/// 独立成纯函数是为了可单测——旧二进制不支持该子命令时这里必须给 error 而不是 null 语义混淆。
/// 容忍 JSON 前后有 MOTD/换行垃圾：取首个 '{' 到末个 '}' 的包络。
fn parseRemoteBuildSha(allocator: std.mem.Allocator, json_text: []const u8) ![]u8 {
    const parsed = try parseRemoteVersion(allocator, json_text);
    defer parsed.deinit();
    const v = parsed.value.object.get("git_sha") orelse return error.NoShaField;
    if (v != .string or v.string.len == 0) return error.NoShaField;
    return allocator.dupe(u8, v.string);
}

fn parseRemoteVersion(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return error.NoJson;
    const end = std.mem.lastIndexOfScalar(u8, text, '}') orelse return error.NoJson;
    if (end < start) return error.NoJson;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text[start .. end + 1], .{}) catch return error.BadJson;
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.BadJson;
    return parsed;
}

var sha_gate_passed = std.atomic.Value(bool).init(false);

/// 分发前构建一致性门（fail-closed）。
/// 教训（2026-10-26）：远端旧二进制与控制机版本字符串相同（v0.5.0）却拒绝 --start-at-ns，
/// cluster status 显示 READY，分发整场 FAIL 且无原因——版本字符串不可信，唯一可信标识是构建 sha。
/// 按 ssh_host 去重探测；进程级记忆，ladder/soak 每步分发不重复付 ssh 开销。
const RemoteProbe = struct {
    telemetry: bool = false,
    clock: ?ClockCheck = null,
};

fn verifyRemoteBuilds(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, endpoints: []const Endpoint, config: cli.Config, probes: ?[]RemoteProbe) !void {
    if (zl_cfg.cluster.use_agent_mode) return;
    const local_sha = build_options.git_sha;
    const check_sha = zl_cfg.cluster.sha_check and !std.mem.eql(u8, local_sha, "unknown") and
        !(config.selected_nodes == null and sha_gate_passed.load(.acquire));
    if (!check_sha and probes == null) return;
    var mismatch = false;
    for (endpoints, 0..) |ep, idx| {
        if (jobCanceled(config)) return error.Canceled;
        if (ep.local) continue;
        for (endpoints[0..idx], 0..) |prior, prior_idx| {
            if (prior.local or !std.mem.eql(u8, prior.ssh_host, ep.ssh_host)) continue;
            if (probes) |found| found[idx] = found[prior_idx];
            break;
        } else {
            try probeRemoteVersion(allocator, zl_cfg, ep, config, check_sha, if (probes) |found| &found[idx] else null, &mismatch);
        }
    }
    if (mismatch) return error.RemoteBuildMismatch;
    if (check_sha and config.selected_nodes == null) sha_gate_passed.store(true, .release);
}

fn probeRemoteVersion(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, ep: Endpoint, config: cli.Config, check_sha: bool, probe: ?*RemoteProbe, mismatch: *bool) !void {
    var cmd: std.ArrayListUnmanaged(u8) = .empty;
    defer cmd.deinit(allocator);
    try cmd.appendSlice(allocator, "timeout 15 ");
    try appendShellArg(&cmd, allocator, zl_cfg.cluster.remote_bin);
    try cmd.appendSlice(allocator, " version --json");
    const started = if (probe != null) ClockReading.capture() else null;
    const res = execSsh(allocator, zl_cfg.cluster.bind_ip, ep.ssh_host, cmd.items, .{
        .host_key_policy = zl_cfg.cluster.host_key_policy,
        .cancel_requested = config.cancel_requested,
    }) catch {
        if (jobCanceled(config)) return error.Canceled;
        if (check_sha) {
            std.debug.print("Remote version probe failed for {s}\n", .{ep.ssh_host});
            mismatch.* = true;
        }
        return;
    };
    const ended = if (probe != null) ClockReading.capture() else null;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        if (check_sha) {
            std.debug.print("Remote version exited unsuccessfully for {s}\n", .{ep.ssh_host});
            mismatch.* = true;
        }
        return;
    }
    const version = parseRemoteVersion(allocator, res.stdout) catch {
        if (check_sha) {
            std.debug.print("Remote version JSON unavailable for {s}\n", .{ep.ssh_host});
            mismatch.* = true;
        }
        return;
    };
    defer version.deinit();
    if (check_sha and !agentBuildMatches(version.value.object)) {
        std.debug.print("Remote build does not match for {s}\n", .{ep.ssh_host});
        mismatch.* = true;
    }
    if (probe) |found| {
        found.clock = readClockCheck(version.value.object, started, ended);
        const value = version.value.object.get("ssh_live_telemetry") orelse return;
        found.telemetry = value == .integer and value.integer == 1;
    }
}

/// 分布式执行工作上下文
pub const LiveInterval = struct {
    t_s: f64,
    interval_s: f64,
    qps: f64,
    errors: u64,
    bytes: u64,
    p99_ms: f64,
    outcomes: ?metrics.RequestOutcomes = null,
    requests: ?u64 = null,
    window_start_ns: u64 = 0,
    window_end_ns: u64 = 0,
    rss_kb: ?u64 = null,
    fds: ?u64 = null,
    histogram: ?metrics.LatencyHistogram = null,

    pub fn jsonStringify(self: *const LiveInterval, writer: anytype) !void {
        try writer.write(.{
            .t_s = self.t_s,
            .interval_s = self.interval_s,
            .qps = self.qps,
            .errors = self.errors,
            .bytes = self.bytes,
            .p99_ms = self.p99_ms,
            .outcomes = self.outcomes,
            .requests = self.requests,
            .window_start_ns = self.window_start_ns,
            .window_end_ns = self.window_end_ns,
            .rss_kb = self.rss_kb,
            .fds = self.fds,
        });
    }
};

pub const live_clock_budget_ns = 150_000_000;

pub const ClockCheck = struct {
    min_offset_ns: i64,
    max_offset_ns: i64,
    out_of_budget: bool,
};

const ClockReading = struct {
    monotonic_before_ns: u64,
    wall_ns: u64,
    monotonic_after_ns: u64,

    fn capture() ClockReading {
        const before = time.nanoTimestamp();
        const wall = time.wallNs();
        return .{ .monotonic_before_ns = before, .wall_ns = wall, .monotonic_after_ns = time.nanoTimestamp() };
    }

    fn followsWithoutStep(end: ClockReading, start: ClockReading) bool {
        if (start.wall_ns == 0 or end.wall_ns < start.wall_ns or
            start.monotonic_before_ns == 0 or start.monotonic_after_ns < start.monotonic_before_ns or
            end.monotonic_before_ns < start.monotonic_after_ns or end.monotonic_after_ns < end.monotonic_before_ns)
            return false;
        // Each wall read falls between two monotonic reads. The elapsed wall
        // time must fit the range of possible monotonic durations.
        const elapsed = end.wall_ns - start.wall_ns;
        return elapsed >= end.monotonic_before_ns - start.monotonic_after_ns and
            elapsed <= end.monotonic_after_ns - start.monotonic_before_ns;
    }
};

fn readClockCheck(obj: std.json.ObjectMap, started: ?ClockReading, ended: ?ClockReading) ?ClockCheck {
    const remote = obj.get("wall_clock_ns") orelse return null;
    if (remote != .integer or remote.integer <= 0) return null;
    return clockCheck(@intCast(remote.integer), started, ended);
}

fn clockCheck(remote_wall_ns: u64, started: ?ClockReading, ended: ?ClockReading) ?ClockCheck {
    const start = started orelse return null;
    const end = ended orelse return null;
    if (remote_wall_ns == 0 or !end.followsWithoutStep(start)) return null;
    // The peer sampled between the controller's sending and receiving timestamps.
    const min = std.math.cast(i64, @as(i128, remote_wall_ns) - @as(i128, end.wall_ns)) orelse return null;
    const max = std.math.cast(i64, @as(i128, remote_wall_ns) - @as(i128, start.wall_ns)) orelse return null;
    return .{ .min_offset_ns = min, .max_offset_ns = max, .out_of_budget = min > live_clock_budget_ns or max < -live_clock_budget_ns };
}

test "cluster: a controller wall-clock step does not produce an offset bound" {
    const epoch = 1_800_000_000_000_000_000;
    const start: ClockReading = .{
        .monotonic_before_ns = 1_000_000_000,
        .wall_ns = epoch,
        .monotonic_after_ns = 1_000_000_020,
    };
    const end: ClockReading = .{
        .monotonic_before_ns = 1_500_000_000,
        .wall_ns = epoch + 500_000_005,
        .monotonic_after_ns = 1_500_000_020,
    };

    var obj: std.json.ObjectMap = .{};
    defer obj.deinit(std.testing.allocator);
    try obj.put(std.testing.allocator, "wall_clock_ns", .{ .integer = epoch - 300_000_000 });
    const steady = readClockCheck(obj, start, end).?;
    try std.testing.expect(steady.out_of_budget);
    try std.testing.expectEqual(@as(i64, -800_000_005), steady.min_offset_ns);
    try std.testing.expectEqual(@as(i64, -300_000_000), steady.max_offset_ns);

    var stepped = end;
    stepped.wall_ns += 200_000_000;
    try std.testing.expect(readClockCheck(obj, start, stepped) == null);
    stepped.wall_ns = end.wall_ns - 200_000_000;
    try std.testing.expect(readClockCheck(obj, start, stepped) == null);
}

pub const LiveEndpoint = struct {
    index: usize,
    host: []const u8,
    bind_ip: []const u8,
    conns: usize,
    state: enum { queued, dispatching, scheduled, running, warming_up, measuring, draining, stopping, disconnected, stopped, failed, completed },
    sample: ?LiveInterval = null,
    sample_received_ns: u64 = 0,
    previous_sample: ?LiveInterval = null,
    sample_loss: ?timeseries.SampleLoss = null,
    previous_sample_received_ns: u64 = 0,
    selected_count: usize = 0,
    clock_check: ?ClockCheck = null,
    clock_status: enum { reference, verified, unverified, out_of_budget } = .unverified,
    clock_probe_count: usize = 0,
};

fn stateFromPhase(phase: runner.Phase) @FieldType(LiveEndpoint, "state") {
    return switch (phase) {
        .scheduled => .scheduled,
        .warming_up => .warming_up,
        .measuring => .measuring,
        .draining => .draining,
        .stopping => .stopping,
    };
}

pub const LiveObserver = struct {
    ctx: *anyopaque,
    publish: *const fn (*anyopaque, LiveEndpoint) void,
    backfill_agent_samples: bool = false,
};

const WorkerCtx = struct {
    allocator: std.mem.Allocator,
    zl_cfg: ZlbenchConfig,
    base_cli_cfg: cli.Config,
    endpoint: Endpoint,
    assigned_conns: usize,
    result: NodeResult,
    /// 堆分配的失败诊断（error_msg 指向它，聚合后集中释放）
    diag_buf: ?[]u8 = null,
    /// 集群统一开跑时刻（墙钟纳秒），0 表示不对齐
    start_at_ns: u64 = 0,
    completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    cancel: ?*const std.atomic.Value(bool) = null,

    observer: ?LiveObserver = null,
    live_index: usize = 0,
    selected_count: usize = 0,
    reported_stopped: bool = false,
    ssh_live: bool = false,
    clock_check: ?ClockCheck = null,
    ssh_clock_start: ?ClockReading = null,
    clock_probe_count: usize = 0,
    live_state: @FieldType(LiveEndpoint, "state") = .queued,
    sample_loss: ?timeseries.SampleLoss = null,
    local_monitor: ?saturation.Monitor = null,

    fn publish(self: *WorkerCtx, state: @FieldType(LiveEndpoint, "state"), sample: ?LiveInterval) void {
        self.live_state = state;
        if (self.observer) |observer| observer.publish(observer.ctx, .{
            .index = self.live_index,
            .host = self.endpoint.ssh_host,
            .bind_ip = if (self.endpoint.local) self.base_cli_cfg.bind_ip orelse "" else self.endpoint.bind_ip,
            .conns = self.assigned_conns,
            .state = state,
            .sample = sample,
            .sample_loss = self.sample_loss,
            .selected_count = self.selected_count,
            .clock_check = self.clock_check,
            .clock_status = if (self.endpoint.local) .reference else if (self.clock_check) |check| blk: {
                if (check.out_of_budget) break :blk .out_of_budget;
                break :blk if (check.min_offset_ns >= -live_clock_budget_ns and
                    check.max_offset_ns <= live_clock_budget_ns) .verified else .unverified;
            } else .unverified,
            .clock_probe_count = self.clock_probe_count,
        });
    }

    fn observeClock(self: *WorkerCtx, check: ClockCheck) void {
        self.clock_probe_count += 1;
        if (self.clock_check == null or !self.clock_check.?.out_of_budget) self.clock_check = check;
    }

    fn onSshClockSend(ctx: *anyopaque) void {
        const self: *WorkerCtx = @ptrCast(@alignCast(ctx));
        self.ssh_clock_start = ClockReading.capture();
    }

    fn onSshClockReply(ctx: *anyopaque, remote_wall_ns: u64) void {
        const end = ClockReading.capture();
        const self: *WorkerCtx = @ptrCast(@alignCast(ctx));
        const check = clockCheck(remote_wall_ns, self.ssh_clock_start, end) orelse return;
        self.observeClock(check);
        self.publish(self.live_state, null);
    }

    fn onSshClockTimeout(ctx: *anyopaque) void {
        const self: *WorkerCtx = @ptrCast(@alignCast(ctx));
        if (self.clock_check != null and self.clock_check.?.out_of_budget) return;
        self.clock_check = null;
        self.publish(self.live_state, null);
    }

    fn onLocalSample(ctx: *anyopaque, sample: runner.ProgressSample) void {
        const self: *WorkerCtx = @ptrCast(@alignCast(ctx));
        if (sample.interval_s <= 0) return;
        if (self.local_monitor) |*monitor| monitor.observe(sample.saturationSample());
        self.publish(.measuring, .{
            .t_s = sample.elapsed_s,
            .interval_s = sample.interval_s,
            .qps = @as(f64, @floatFromInt(sample.delta_requests)) / sample.interval_s,
            .errors = sample.delta_errors,
            .outcomes = sample.outcomes,
            .requests = sample.delta_requests,
            .window_start_ns = sample.window_start_ns,
            .window_end_ns = sample.window_end_ns,
            .rss_kb = if (sample.rss_kb > 0) sample.rss_kb else null,
            .fds = if (sample.fds > 0) sample.fds else null,
            .histogram = if (sample.latency_histogram) |histogram| histogram.* else null,
            .bytes = sample.delta_bytes,
            .p99_ms = @as(f64, @floatFromInt(sample.p99_ns)) / 1_000_000,
        });
    }

    fn onLocalPhase(ctx: *anyopaque, phase: runner.Phase) void {
        const self: *WorkerCtx = @ptrCast(@alignCast(ctx));
        self.publish(stateFromPhase(phase), null);
    }

    fn onSshTelemetry(ctx: *anyopaque, line: []const u8) void {
        const self: *WorkerCtx = @ptrCast(@alignCast(ctx));
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        if (parsed.value.object.get("phase")) |value| {
            if (value == .string) {
                if (std.meta.stringToEnum(runner.Phase, value.string)) |phase| {
                    self.publish(stateFromPhase(phase), null);
                }
            }
        } else if (parseLiveInterval(self.allocator, parsed.value)) |sample| {
            self.publish(.measuring, sample);
        }
    }

    fn cancelRequested(self: *const WorkerCtx) bool {
        return if (self.cancel) |flag| flag.load(.acquire) else false;
    }

    fn spawn(self: *WorkerCtx) !std.Thread {
        return std.Thread.spawn(.{}, WorkerCtx.run, .{self});
    }

    pub fn run(self: *WorkerCtx) void {
        defer self.completed.store(true, .release);
        defer self.publish(if (self.result.success) .completed else if (self.reported_stopped or self.cancelRequested()) .stopped else .failed, null);
        self.publish(.dispatching, null);

        self.result = NodeResult{
            .endpoint = self.endpoint,
            .conns = self.assigned_conns,
            .success = false,
        };

        if (self.endpoint.local) {
            var config = self.base_cli_cfg;
            self.result.endpoint.bind_ip = config.bind_ip orelse "";
            config.connections = self.assigned_conns;
            config.threads = @max(1, @min(config.threads, self.assigned_conns));
            config.start_at_ns = self.start_at_ns;
            if (self.cancel) |cancel| config.cancel_requested = cancel;
            var resolved_ip: ?[]const u8 = null;
            const url = config.url;
            if (address.parseIpLiteral(url.host, 0) == null and config.target_ip_owned == null) {
                const resolved = switch (config.dns_resolver) {
                    .posix => cli.resolveHostDual(self.allocator, url.host, config.prefer_ipv6),
                    .zlstack => cli.resolveHostZlstackDual(self.allocator, url.host, config.prefer_ipv6),
                } catch |err| {
                    self.result.error_msg = @errorName(err);
                    return;
                };
                resolved_ip = resolved.ip;
                config.target_ip = resolved.ip;
                config.is_ipv6 = resolved.family == .ipv6;
            }
            defer if (resolved_ip) |ip| self.allocator.free(ip);
            self.publish(.scheduled, null);
            const hook: ?runner.SampleHook = if (self.observer != null)
                .{ .ctx = self, .interval_s = 1, .on_sample = onLocalSample, .include_histogram = true, .on_phase = onLocalPhase }
            else
                null;
            self.local_monitor = saturation.Monitor.init(config.proto != .h3);
            var agg = runner.runEngineWithHook(self.allocator, config, true, hook) catch |err| {
                self.result.error_msg = @errorName(err);
                return;
            };
            self.local_monitor.?.applyTo(&agg);
            self.result.success = agg.valid and !agg.aborted;
            self.result.client_samples = agg.client_samples;
            self.result.client_softnet_drops = if (agg.client_samples > 0) agg.client_softnet_drops else null;
            self.result.client_cpu_pct_peak = agg.client_cpu_pct_peak;
            self.result.client_saturation = agg.client_saturation;
            self.result.remote_valid = self.result.success;
            self.result.qps = agg.qps;
            self.result.mb_s = agg.throughput_mb_s;
            self.result.p99_ms = @as(f64, @floatFromInt(agg.latency.percentile(99))) / 1_000_000;
            if (!self.result.success and self.result.error_msg == null) self.result.error_msg = agg.validity_reason;
            self.result.requests_sent = agg.requests_sent;
            self.result.requests_completed = agg.requests_completed;
            self.result.requests_failed = agg.requests_failed;
            self.result.requests_aborted_at_stop = agg.requests_aborted_at_stop;
            self.result.requests_drained_completed = agg.requests_drained_completed;
            self.result.requests_drained_failed = agg.requests_drained_failed;
            self.result.requests_drained_non_2xx = agg.requests_drained_non_2xx;
            self.result.status_2xx = agg.status_2xx;
            self.result.status_3xx = agg.status_3xx;
            self.result.status_4xx = agg.status_4xx;
            self.result.status_5xx = agg.status_5xx;
            self.result.status_other = agg.status_other;
            self.result.bytes_sent = agg.bytes_sent;
            self.result.bytes_received = agg.bytes_received;
            self.result.errors_connect = agg.errors_connect;
            self.result.errors_timeout = agg.errors_timeout;
            self.result.errors_read_write = agg.errors_read_write;
            self.result.duration_s = agg.duration_s;
            self.result.drain_duration_s = agg.drain_duration_s;
            self.result.generator = agg.generator;
            self.result.worker_cpu_ids = agg.worker_cpu_ids;
            self.result.failure_latency = agg.failure_latency;
            self.result.latency_count = agg.latency.count;
            self.result.latency_min_ns = agg.latency.min_ns;
            self.result.latency_max_ns = agg.latency.max_ns;
            self.result.latency_sum_ns = agg.latency.sum_ns;
            const sparse = self.allocator.alloc(u8, 32768) catch {
                self.result.success = false;
                self.result.remote_valid = false;
                return;
            };
            const encoded = agg.latency.writeSparseBuckets(sparse);
            self.result.latency_buckets = self.allocator.dupe(u8, encoded) catch {
                self.allocator.free(sparse);
                self.result.success = false;
                self.result.remote_valid = false;
                return;
            };
            self.allocator.free(sparse);
            return;
        }

        // fail-closed：URL 含 shell 元字符时拒绝远程执行，防止命令注入
        if (!isSafeUrlForShell(self.base_cli_cfg.raw_url)) {
            self.result.error_msg = "unsafe url rejected (shell metachar)";
            return;
        }

        // P1-5: Agent 模式——通过 HTTP RPC 分发到常驻 Agent daemon
        if (self.zl_cfg.cluster.use_agent_mode) {
            self.runViaAgent() catch |err| {
                if (self.result.error_msg == null) self.result.error_msg = @errorName(err);
            };
            return;
        }

        // SSH 模式（默认）

        const assigned_threads = @max(1, @min(self.base_cli_cfg.threads, self.assigned_conns));
        const params = RemoteParams.from(
            self.base_cli_cfg,
            self.endpoint.bind_ip,
            self.assigned_conns,
            assigned_threads,
            self.start_at_ns,
        );
        const remote_cmd = buildRemoteCommandObserved(self.allocator, params, self.zl_cfg.cluster.remote_bin, self.ssh_live) catch {
            self.result.error_msg = "remote command build failed";
            return;
        };
        defer self.allocator.free(remote_cmd);

        const res = execSsh(self.allocator, self.zl_cfg.cluster.bind_ip, self.endpoint.ssh_host, remote_cmd, .{
            .host_key_policy = self.zl_cfg.cluster.host_key_policy,
            .cancel_requested = self.cancel,
            .stderr_observer = if (self.ssh_live) .{ .ctx = self, .prefix = timeseries.telemetry_prefix, .on_line = onSshTelemetry } else null,
            .clock_observer = if (self.observer != null) .{
                .ctx = self,
                .on_send = onSshClockSend,
                .on_reply = onSshClockReply,
                .on_timeout = onSshClockTimeout,
            } else null,
        }) catch |err| {
            self.diag_buf = std.fmt.allocPrint(self.allocator, "ssh exec failed: {any}", .{err}) catch null;
            self.result.error_msg = self.diag_buf;
            return;
        };
        defer self.allocator.free(res.stdout);
        defer self.allocator.free(res.stderr);

        // 解析远端 stdout 中的 JSON 报告
        const json_start = std.mem.indexOfScalar(u8, res.stdout, '{') orelse {
            self.diag_buf = remoteDiagnostics(self.allocator, res, "远端 stdout 不含 JSON");
            self.result.error_msg = self.diag_buf;
            return;
        };
        const json_slice = res.stdout[json_start..];

        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, json_slice, .{}) catch {
            self.diag_buf = remoteDiagnostics(self.allocator, res, "远端 JSON 解析失败");
            self.result.error_msg = self.diag_buf;
            return;
        };
        defer parsed.deinit();

        self.applyReport(parsed.value);
        const clean_exit = res.term == .exited and res.term.exited == 0;
        self.result.success = clean_exit and self.result.remote_valid;
        if (!clean_exit) {
            self.diag_buf = remoteDiagnostics(self.allocator, res, "远端进程非零退出");
            self.result.error_msg = self.diag_buf;
        }
    }

    /// 把一份 run JSON 报告套用到节点结果。SSH stdout 与 Agent `status.report`
    /// 共用同一份解析，避免两条分发路径的字段集合各自演化后漂移。
    fn applyReport(self: *WorkerCtx, root: std.json.Value) void {
        if (root != .object) return;
        if (root.object.get("worker_cpu_ids")) |value| {
            if (self.base_cli_cfg.collect_worker_affinity) {
                const threads = @max(1, @min(self.base_cli_cfg.threads, self.assigned_conns));
                if (readWorkerCpuIds(self.allocator, value, threads)) |ids| {
                    if (self.result.worker_cpu_ids) |old| self.allocator.free(old);
                    self.result.worker_cpu_ids = ids;
                }
            }
        }
        self.result.qps = readRemoteNumber(root.object, "qps") orelse 0;
        self.result.mb_s = readRemoteNumber(root.object, "throughput_mb_s") orelse 0;
        self.result.duration_s = readRemoteNumber(root.object, "duration_s") orelse 0;
        self.result.drain_duration_s = readRemoteNumber(root.object, "drain_duration_s") orelse 0;
        if (root.object.get("client_softnet_drops")) |value| {
            if (value == .integer and value.integer >= 0) self.result.client_softnet_drops = @intCast(value.integer);
        }
        if (root.object.get("generator")) |value| {
            const parsed = std.json.parseFromValue(metrics.GeneratorMetrics, self.allocator, value, .{ .ignore_unknown_fields = true }) catch null;
            if (parsed) |diagnostics| {
                defer diagnostics.deinit();
                self.result.generator = diagnostics.value;
            }
        }

        var malformed_counter = false;
        inline for (.{
            "requests_sent",              "requests_completed",      "requests_failed",          "status_2xx",
            "status_3xx",                 "status_4xx",              "status_5xx",               "status_other",
            "errors_connect",             "errors_timeout",          "errors_read_write",        "requests_aborted_at_stop",
            "requests_drained_completed", "requests_drained_failed", "requests_drained_non_2xx", "bytes_sent",
            "bytes_received",
        }) |field| {
            if (root.object.get(field)) |value| {
                if (value == .integer and value.integer >= 0) {
                    @field(self.result, field) = @intCast(value.integer);
                } else {
                    malformed_counter = true;
                }
            }
        }
        const failure_stats = root.object.get("failed_latency_stats");
        const failure_buckets = root.object.get("failed_latency_buckets");
        self.result.failure_latency = if (failure_stats == null and failure_buckets == null)
            metrics.LatencyHistogram{}
        else
            readFailureHistogram(self.allocator, failure_stats, failure_buckets);

        // 直方图原始分布：必须 dupe（parsed 随后 deinit），缺失时聚合阶段 fail-closed
        if (root.object.get("latency_buckets")) |v| {
            if (v == .string and v.string.len > 0) {
                self.result.latency_buckets = self.allocator.dupe(u8, v.string) catch null;
            }
        }
        if (root.object.get("latency_stats")) |v| {
            if (v == .object) {
                if (v.object.get("count")) |c| {
                    if (c == .integer and c.integer >= 0) self.result.latency_count = @intCast(c.integer);
                }
                if (v.object.get("min_ns")) |c| {
                    if (c == .integer and c.integer >= 0) self.result.latency_min_ns = @intCast(c.integer);
                }
                if (v.object.get("max_ns")) |c| {
                    if (c == .integer and c.integer >= 0) self.result.latency_max_ns = @intCast(c.integer);
                }
                if (v.object.get("sum_ns")) |c| {
                    if (c == .integer and c.integer >= 0) self.result.latency_sum_ns = @intCast(c.integer);
                }
            }
        }

        if (root.object.get("latency_ms")) |lat| {
            if (lat == .object) {
                if (lat.object.get("p50")) |p| {
                    if (p == .float) self.result.p50_ms = p.float;
                    if (p == .integer) self.result.p50_ms = @as(f64, @floatFromInt(p.integer));
                }
                if (lat.object.get("p90")) |p| {
                    if (p == .float) self.result.p90_ms = p.float;
                    if (p == .integer) self.result.p90_ms = @as(f64, @floatFromInt(p.integer));
                }
                if (lat.object.get("p99")) |p| {
                    if (p == .float) self.result.p99_ms = p.float;
                    if (p == .integer) self.result.p99_ms = @as(f64, @floatFromInt(p.integer));
                }
                if (lat.object.get("max")) |p| {
                    if (p == .float) self.result.max_ms = p.float;
                    if (p == .integer) self.result.max_ms = @as(f64, @floatFromInt(p.integer));
                }
            }
        }

        applyRemoteClientMetrics(&self.result, root);
        if (malformed_counter) self.result.remote_valid = false;
    }

    fn runViaAgent(self: *WorkerCtx) !void {
        const host = self.endpoint.ssh_host;
        const port = self.zl_cfg.cluster.agent_port;
        const addresses = try lookupAgent(self.allocator, host, port);
        defer agent_socket.freeaddrinfo(addresses);

        const authority = if (std.mem.indexOfScalar(u8, host, ':') != null)
            try std.fmt.allocPrint(self.allocator, "[{s}]:{d}", .{ host, port })
        else
            try std.fmt.allocPrint(self.allocator, "{s}:{d}", .{ host, port });
        defer self.allocator.free(authority);

        const token = if (std.c.getenv("ZLBENCH_API_TOKEN")) |p| std.mem.span(p) else "";
        if (std.mem.indexOfAny(u8, token, "\r\n") != null) return error.InvalidAgentToken;
        const auth = if (token.len > 0) try std.fmt.allocPrint(self.allocator, "Authorization: Bearer {s}\r\n", .{token}) else "";
        defer if (auth.len > 0) self.allocator.free(auth);

        const params = RemoteParams.from(
            self.base_cli_cfg,
            self.endpoint.bind_ip,
            self.assigned_conns,
            @max(1, @min(self.base_cli_cfg.threads, self.assigned_conns)),
            self.start_at_ns,
        );
        const body = try buildAgentBodyObserved(self.allocator, params, self.observer != null);
        defer self.allocator.free(body);
        const dispatch = try std.fmt.allocPrint(
            self.allocator,
            "POST /agent/v1/task/dispatch HTTP/1.1\r\nHost: {s}\r\n{s}Content-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ authority, auth, body.len, body },
        );
        defer self.allocator.free(dispatch);

        // Allocate all report space before admitting work on the agent.
        const backfill = if (self.observer) |watch| watch.backfill_agent_samples else false;
        const page_budget: usize = if (backfill) 5 * timeseries.max_histogram_row_bytes else 0;
        const response = try self.allocator.alloc(u8, 4 * 1024 * 1024 + 8192 + page_budget);
        defer self.allocator.free(response);
        const stop_buf = try self.allocator.alloc(u8, authority.len + auth.len + 256);
        defer self.allocator.free(stop_buf);

        const check_build = self.zl_cfg.cluster.sha_check and !std.mem.eql(u8, build_options.git_sha, "unknown");
        if (check_build) {
            if (self.cancelRequested()) return error.Canceled;
            var health_buf: [512]u8 = undefined;
            const health_request = try std.fmt.bufPrint(&health_buf, "GET /agent/v1/health HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{authority});
            const health = try sendAgentRpc(addresses, health_request, response);
            if (health.code != 200) return error.AgentBuildMismatch;
            var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, health.body, .{});
            defer parsed.deinit();
            if (parsed.value != .object or !agentBuildMatches(parsed.value.object)) return error.AgentBuildMismatch;
        }

        if (self.cancelRequested()) return error.Canceled;
        const accepted = try sendAgentRpc(addresses, dispatch, response);
        if (accepted.code != 202) {
            self.diag_buf = std.fmt.allocPrint(self.allocator, "agent dispatch rejected: HTTP {d}", .{accepted.code}) catch null;
            self.result.error_msg = self.diag_buf;
            return error.AgentDispatchRejected;
        }
        const task_id = try acceptedTaskId(self.allocator, accepted.body);
        self.publish(.scheduled, null);

        const stop_request = try std.fmt.bufPrint(stop_buf, "POST /agent/v1/task/stop?task={d} HTTP/1.1\r\nHost: {s}\r\n{s}Content-Length: 0\r\nConnection: close\r\n\r\n", .{ task_id, authority, auth });
        var status_buf: [512]u8 = undefined;
        var sample_cursor: u64 = 0;

        var terminal = false;
        var stop_acknowledged = false;
        defer if (!terminal and !stop_acknowledged) {
            _ = sendAgentRpc(addresses, stop_request, response) catch null;
        };

        const wait_s = self.base_cli_cfg.duration_s + self.base_cli_cfg.warmup_s + NODE_TIMEOUT_GRACE_S;
        const deadline_ns = time.nanoTimestamp() + @as(u64, @intFromFloat(wait_s * 1_000_000_000.0));
        var cancellation_deadline: ?u64 = null;
        var next_poll_ns: u64 = 0;
        while (time.nanoTimestamp() < (cancellation_deadline orelse deadline_ns)) {
            const now = time.nanoTimestamp();
            if (self.cancelRequested() and cancellation_deadline == null) {
                cancellation_deadline = now + 9_000_000_000;
                next_poll_ns = now;
            }
            if (now < next_poll_ns) {
                time.sleepNs(@min(next_poll_ns - now, 50_000_000));
                continue;
            }
            next_poll_ns = now + 500_000_000;
            if (cancellation_deadline != null and !stop_acknowledged) {
                if (sendAgentRpc(addresses, stop_request, response)) |stop| {
                    if (stop.code == 404) return error.AgentTaskExpired;
                    stop_acknowledged = stop.code == 200;
                } else |_| {}
            }

            const status_request = if (backfill)
                try std.fmt.bufPrint(&status_buf, "GET /agent/v1/task/status?task={d}&sample_cursor={d} HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{ task_id, sample_cursor, authority })
            else
                try std.fmt.bufPrint(&status_buf, "GET /agent/v1/task/status?task={d} HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{ task_id, authority });
            const clock_start = if (self.observer != null) ClockReading.capture() else null;
            const status = sendAgentRpc(addresses, status_request, response) catch {
                self.publish(.disconnected, null);
                continue;
            };
            const clock_end = if (self.observer != null) ClockReading.capture() else null;
            if (status.code == 404) return error.AgentTaskExpired;
            if (status.code != 200) return error.AgentStatusRejected;
            var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, status.body, .{}) catch return error.InvalidAgentStatus;
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidAgentStatus;
            const obj = parsed.value.object;
            if (agentTaskId(obj) != task_id) return error.MismatchedAgentTask;

            if (check_build and !agentBuildMatches(obj)) return error.AgentBuildMismatch;
            if (readClockCheck(obj, clock_start, clock_end)) |probe| self.observeClock(probe);

            const state = obj.get("status") orelse return error.InvalidAgentStatus;
            if (state != .string) return error.InvalidAgentStatus;
            const completed = std.mem.eql(u8, state.string, "COMPLETED");
            const stopped = std.mem.eql(u8, state.string, "STOPPED");
            const failed = std.mem.eql(u8, state.string, "FAILED");
            if (obj.get("sample_loss")) |value| {
                if (value == .string) self.sample_loss = std.meta.stringToEnum(timeseries.SampleLoss, value.string);
            }
            var paged = false;
            if (backfill) {
                if (obj.get("sample_page")) |page| {
                    if (page == .object) {
                        paged = true;
                        if (try self.ingestAgentPage(page.object, &sample_cursor)) {
                            next_poll_ns = 0;
                            continue;
                        }
                    }
                }
            }
            if (!completed and !failed and !stopped) {
                var interval: ?LiveInterval = null;
                var phase: ?runner.Phase = null;
                if (self.observer != null) {
                    if (obj.get("phase")) |value| {
                        if (value == .string) phase = std.meta.stringToEnum(runner.Phase, value.string);
                    }
                    if (obj.get("sample")) |sample| {
                        if (!paged) interval = parseLiveInterval(self.allocator, sample);
                    }
                }
                const stop_pending = if (obj.get("stop_requested")) |value| value == .bool and value.bool else false;
                const live_state: @FieldType(LiveEndpoint, "state") = if (stop_pending) .stopping else if (phase) |stage| stateFromPhase(stage) else if (interval != null or (paged and self.live_state == .measuring)) .measuring else if (std.mem.eql(u8, state.string, "SCHEDULED")) .scheduled else .running;
                self.publish(live_state, interval);
                continue;
            }
            terminal = true;
            self.reported_stopped = stopped;
            if (obj.get("report")) |report| self.applyReport(report);
            self.result.success = completed and self.result.remote_valid;
            if (!self.result.success) self.result.error_msg = if (stopped) "agent task stopped" else "agent task failed or report invalid";
            return;
        }
        return if (cancellation_deadline != null) error.Canceled else error.AgentTaskTimeout;
    }

    fn ingestAgentPage(self: *WorkerCtx, page: std.json.ObjectMap, cursor: *u64) !bool {
        const next = page.get("next_cursor") orelse return error.InvalidAgentStatus;
        const more = page.get("more") orelse return error.InvalidAgentStatus;
        const items = page.get("items") orelse return error.InvalidAgentStatus;
        if (next != .integer or next.integer < 0 or more != .bool or items != .array) return error.InvalidAgentStatus;
        const offset: u64 = @intCast(next.integer);
        if (offset < cursor.* or (offset == cursor.* and (more.bool or items.array.items.len > 0))) return error.InvalidAgentStatus;
        for (items.array.items) |value| {
            if (parseLiveInterval(self.allocator, value)) |sample| self.publish(.measuring, sample);
        }
        cursor.* = offset;
        return more.bool;
    }
};

fn parseLiveInterval(allocator: std.mem.Allocator, value: std.json.Value) ?LiveInterval {
    if (value != .object) return null;
    const parsed = std.json.parseFromValue(LiveInterval, allocator, value, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    var sample = parsed.value;
    if (!std.math.isFinite(sample.t_s) or sample.t_s <= 0 or !std.math.isFinite(sample.interval_s) or sample.interval_s <= 0 or
        !std.math.isFinite(sample.qps) or sample.qps < 0 or !std.math.isFinite(sample.p99_ms) or sample.p99_ms < 0) return null;
    sample.histogram = readLiveHistogram(allocator, value.object.get("latency_histogram"));
    if (sample.rss_kb == 0) sample.rss_kb = null;
    if (sample.fds == 0) sample.fds = null;
    return sample;
}

fn readLiveHistogram(allocator: std.mem.Allocator, encoded: ?std.json.Value) ?metrics.LatencyHistogram {
    const value = encoded orelse return null;
    const Wire = struct { version: u32, count: u64, max_ns: u64, buckets: []const u8 };
    const parsed = std.json.parseFromValue(Wire, allocator, value, .{}) catch return null;
    defer parsed.deinit();
    const wire = parsed.value;
    if (wire.version != 1 or wire.count > std.math.maxInt(i64) or wire.max_ns > std.math.maxInt(i64)) return null;
    var histogram: metrics.LatencyHistogram = .{ .count = wire.count, .max_ns = wire.max_ns };
    histogram.loadSparseBuckets(wire.buckets) catch return null;
    var total: u128 = 0;
    for (histogram.buckets) |count| total += count;
    return if (total == wire.count) histogram else null;
}

fn readWorkerCpuIds(allocator: std.mem.Allocator, value: std.json.Value, threads: usize) ?[]?u16 {
    if (value != .array or value.array.items.len != threads) return null;
    const parsed = std.json.parseFromValue([]?u16, allocator, value, .{}) catch return null;
    defer parsed.deinit();
    return allocator.dupe(?u16, parsed.value) catch null;
}

fn readFailureHistogram(allocator: std.mem.Allocator, stats: ?std.json.Value, buckets: ?std.json.Value) ?metrics.LatencyHistogram {
    const stats_value = stats orelse return null;
    const buckets_value = buckets orelse return null;
    if (buckets_value != .string) return null;
    const Wire = struct { count: u64, sum_ns: u128, min_ns: u64, max_ns: u64 };
    const parsed = std.json.parseFromValue(Wire, allocator, stats_value, .{}) catch return null;
    defer parsed.deinit();
    const wire = parsed.value;
    if (wire.min_ns > wire.max_ns or
        wire.sum_ns < @as(u128, wire.min_ns) * wire.count or
        wire.sum_ns > @as(u128, wire.max_ns) * wire.count)
    {
        return null;
    }
    var histogram = metrics.LatencyHistogram{
        .count = wire.count,
        .min_ns = wire.min_ns,
        .max_ns = wire.max_ns,
        .sum_ns = wire.sum_ns,
    };
    histogram.loadSparseBuckets(buckets_value.string) catch return null;
    var total: u128 = 0;
    for (histogram.buckets) |count| total += count;
    return if (total == wire.count) histogram else null;
}

fn mergeFailureHistogram(dest: *metrics.LatencyHistogram, node: *const NodeResult) bool {
    const histogram = if (node.failure_latency) |*value| value else return false;
    if (histogram.count != node.requests_failed) return false;
    dest.merge(histogram);
    return true;
}

const agent_socket = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("netdb.h");
    @cInclude("unistd.h");
    @cInclude("errno.h");
});

const AgentHttpResponse = struct {
    code: u16,
    body: []const u8,
};

fn lookupAgent(allocator: std.mem.Allocator, host: []const u8, port: u16) !*agent_socket.addrinfo {
    const host_z = try allocator.dupeZ(u8, host);
    defer allocator.free(host_z);
    var port_buf: [16]u8 = undefined;
    const port_str = try std.fmt.bufPrintZ(&port_buf, "{d}", .{port});
    var hints = std.mem.zeroes(agent_socket.addrinfo);
    hints.ai_family = agent_socket.AF_UNSPEC;
    hints.ai_socktype = agent_socket.SOCK_STREAM;
    var addr_list: ?*agent_socket.addrinfo = null;
    if (agent_socket.getaddrinfo(host_z.ptr, port_str.ptr, &hints, &addr_list) != 0) return error.AgentLookupFailed;
    return addr_list orelse error.AgentLookupFailed;
}

pub const EndpointProbe = struct {
    reachable: bool = true,
    free_slots: ?u64 = null,
    source_present: ?bool = null,
    error_reason: ?[]const u8 = null,
};

pub fn probeEndpoint(allocator: std.mem.Allocator, cfg: *const config_mod.ClusterConfig, endpoint: Endpoint) !EndpointProbe {
    if (endpoint.local) return .{};
    if (!cfg.use_agent_mode) {
        const result = try execSsh(allocator, cfg.bind_ip, endpoint.ssh_host, "ip -o addr show", .{
            .host_key_policy = cfg.host_key_policy,
            .timeout_s = 4,
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) return error.SshProbeFailed;
        return .{ .source_present = if (endpoint.bind_ip.len > 0) hasAddress(result.stdout, endpoint.bind_ip) else null };
    }

    const addresses = try lookupAgent(allocator, endpoint.ssh_host, cfg.agent_port);
    defer agent_socket.freeaddrinfo(addresses);
    var buf: [2048]u8 = undefined;
    const reply = try sendAgentRpc(addresses, "GET /agent/v1/health HTTP/1.1\r\nHost: zlbench-agent\r\nConnection: close\r\n\r\n", &buf);
    if (reply.code != 200) return error.AgentHealthFailed;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, reply.body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.AgentHealthFailed;
    const fields = parsed.value.object;
    var result: EndpointProbe = .{};
    if (fields.get("max_tasks")) |max| {
        const busy = fields.get("busy_tasks") orelse return error.AgentHealthFailed;
        if (max != .integer or busy != .integer or max.integer < 0 or busy.integer < 0) return error.AgentHealthFailed;
        result.free_slots = @intCast(max.integer -| @min(max.integer, busy.integer));
    }
    if (endpoint.bind_ip.len > 0) {
        result.source_present = probeAgentSource(allocator, addresses, endpoint.bind_ip, &buf) catch |err| {
            result.error_reason = @errorName(err);
            return result;
        };
    }
    return result;
}

fn probeAgentSource(allocator: std.mem.Allocator, addresses: *agent_socket.addrinfo, source: []const u8, buf: []u8) !?bool {
    if (std.mem.indexOfScalar(u8, source, 0) != null or address.parseBindLiteral(source) == null) return error.InvalidSourceIp;
    const token = if (std.c.getenv("ZLBENCH_API_TOKEN")) |p| std.mem.span(p) else "";
    if (std.mem.indexOfAny(u8, token, "\r\n") != null) return error.InvalidAgentToken;
    const auth = if (token.len > 0) try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}\r\n", .{token}) else "";
    defer if (auth.len > 0) allocator.free(auth);
    const request = try std.fmt.allocPrint(allocator, "POST /agent/v1/probe/source HTTP/1.1\r\nHost: zlbench-agent\r\n{s}Content-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ auth, source.len, source });
    defer allocator.free(request);
    const reply = try sendAgentRpc(addresses, request, buf);
    if (reply.code == 404) return null;
    if (reply.code == 401) return error.AgentProbeUnauthorized;
    if (reply.code != 200) return error.AgentSourceProbeFailed;
    const parsed = try std.json.parseFromSlice(struct { source_present: bool }, allocator, reply.body, .{});
    defer parsed.deinit();
    return parsed.value.source_present;
}

fn sendAgentRpc(addresses: *agent_socket.addrinfo, req: []const u8, buf: []u8) !AgentHttpResponse {
    var next: ?*agent_socket.addrinfo = addresses;
    while (next) |ai| : (next = ai.ai_next) {
        const fd = agent_socket.socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol);
        if (fd < 0) continue;
        defer _ = agent_socket.close(fd);
        const tv = agent_socket.struct_timeval{ .tv_sec = 2, .tv_usec = 0 };
        _ = agent_socket.setsockopt(fd, agent_socket.SOL_SOCKET, agent_socket.SO_RCVTIMEO, &tv, @sizeOf(agent_socket.struct_timeval));
        _ = agent_socket.setsockopt(fd, agent_socket.SOL_SOCKET, agent_socket.SO_SNDTIMEO, &tv, @sizeOf(agent_socket.struct_timeval));
        if (agent_socket.connect(fd, ai.ai_addr, ai.ai_addrlen) != 0) continue;

        var sent: usize = 0;
        while (sent < req.len) {
            const n = agent_socket.send(fd, req[sent..].ptr, req.len - sent, agent_socket.MSG_NOSIGNAL);
            if (n < 0 and std.c._errno().* == agent_socket.EINTR) continue;
            if (n <= 0) return error.AgentSendFailed;
            sent += @intCast(n);
        }

        const data = try http_request.readResponse(fd, buf);
        const line_end = std.mem.indexOf(u8, data, "\r\n") orelse return error.InvalidAgentHttpResponse;
        var line = std.mem.splitScalar(u8, data[0..line_end], ' ');
        const version = line.next() orelse return error.InvalidAgentHttpResponse;
        if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0"))
            return error.InvalidAgentHttpResponse;
        const code = try std.fmt.parseInt(u16, line.next() orelse return error.InvalidAgentHttpResponse, 10);
        const body_start = std.mem.indexOf(u8, data, "\r\n\r\n") orelse return error.InvalidAgentHttpResponse;
        return .{ .code = code, .body = data[body_start + 4 ..] };
    }
    return error.AgentConnectFailed;
}

fn agentBuildMatches(object: std.json.ObjectMap) bool {
    const sha = object.get("git_sha") orelse return false;
    return sha == .string and std.mem.eql(u8, sha.string, build_options.git_sha);
}

fn agentTaskId(object: std.json.ObjectMap) ?u64 {
    const id = object.get("task_id") orelse return null;
    return if (id == .integer and id.integer > 0) @intCast(id.integer) else null;
}

fn acceptedTaskId(allocator: std.mem.Allocator, body: []const u8) !u64 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.MissingAgentTaskId;
    return agentTaskId(parsed.value.object) orelse error.MissingAgentTaskId;
}

test "cluster: dispatch task ID must be a positive integer" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(u64, 42), try acceptedTaskId(allocator, "{\"task_id\":42}"));
    for ([_][]const u8{ "{}", "{\"task_id\":0}", "{\"task_id\":-1}", "{\"task_id\":\"42\"}" }) |body| {
        try std.testing.expectError(error.MissingAgentTaskId, acceptedTaskId(allocator, body));
    }
}

fn readRemoteNumber(object: std.json.ObjectMap, key: []const u8) ?f64 {
    const value = object.get(key) orelse return null;
    const number: f64 = switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        else => return null,
    };
    return if (std.math.isFinite(number) and number >= 0) number else null;
}

/// Missing or malformed remote validity and telemetry cannot establish a valid sample.
fn applyRemoteClientMetrics(result: *NodeResult, root: std.json.Value) void {
    result.remote_valid = false;
    result.client_saturation = "unknown";
    if (root != .object) return;
    for ([_][]const u8{ "requests_drained_completed", "requests_drained_failed", "requests_drained_non_2xx" }) |field| {
        const value = root.object.get(field) orelse return;
        if (value != .integer or value.integer < 0) return;
    }
    const drain_duration = root.object.get("drain_duration_s") orelse return;
    if (drain_duration == .float) {
        if (!std.math.isFinite(drain_duration.float) or drain_duration.float < 0) return;
    } else if (drain_duration != .integer or drain_duration.integer < 0) return;
    var has_samples = false;
    var has_cpu = false;
    var has_saturation = false;
    if (root.object.get("client_samples")) |v| {
        if (v == .integer and v.integer > 0) {
            result.client_samples = @intCast(v.integer);
            has_samples = true;
        }
    }
    if (root.object.get("client_cpu_pct_peak")) |v| {
        if (v == .float and std.math.isFinite(v.float) and v.float >= 0) {
            result.client_cpu_pct_peak = v.float;
            has_cpu = true;
        }
        if (v == .integer and v.integer >= 0) {
            result.client_cpu_pct_peak = @floatFromInt(v.integer);
            has_cpu = true;
        }
    }
    if (root.object.get("client_saturation")) |v| {
        if (v == .string) {
            if (std.mem.eql(u8, v.string, "none")) {
                result.client_saturation = "none";
                has_saturation = true;
            } else if (std.mem.eql(u8, v.string, "critical")) {
                result.client_saturation = "critical";
                has_saturation = true;
            } else if (std.mem.eql(u8, v.string, "warning")) {
                result.client_saturation = "warning";
                has_saturation = true;
            }
        }
    }
    if (root.object.get("valid")) |v| {
        if (v == .bool) result.remote_valid = v.bool and has_samples and has_cpu and has_saturation;
    }
}

fn addRemoteClientMetrics(agg: *metrics.AggregatedMetrics, result: *const NodeResult) void {
    agg.client_samples +|= result.client_samples;
    agg.client_softnet_drops +|= result.client_softnet_drops orelse 0;
    agg.client_cpu_pct_peak = @max(agg.client_cpu_pct_peak, result.client_cpu_pct_peak);
    if (std.mem.eql(u8, result.client_saturation, "critical")) {
        agg.client_saturation = "critical";
    } else if (std.mem.eql(u8, result.client_saturation, "warning") and
        !std.mem.eql(u8, agg.client_saturation, "critical"))
    {
        agg.client_saturation = "warning";
    }
}

fn startNodeWorkers(
    contexts: []WorkerCtx,
    threads: []std.Thread,
    cancel: *std.atomic.Value(bool),
    started: *usize,
    comptime spawn: fn (*WorkerCtx) anyerror!std.Thread,
) !void {
    errdefer {
        cancel.store(true, .release);
        for (threads[0..started.*]) |thread| thread.join();
    }
    for (contexts, threads) |*ctx, *thread| {
        thread.* = try spawn(ctx);
        started.* += 1;
    }
}

test "cluster: partial startup cancels and joins already running workers" {
    const fixture = struct {
        fn spawn(ctx: *WorkerCtx) !std.Thread {
            if (ctx.assigned_conns == 2) return error.SimulatedSpawnFailure;
            return std.Thread.spawn(.{}, run, .{ctx});
        }

        fn run(ctx: *WorkerCtx) void {
            while (!ctx.cancelRequested()) time.sleepNs(1_000_000);
            ctx.completed.store(true, .release);
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    var contexts = [_]WorkerCtx{
        .{
            .allocator = std.testing.allocator,
            .zl_cfg = undefined,
            .base_cli_cfg = undefined,
            .endpoint = undefined,
            .assigned_conns = 1,
            .result = undefined,
            .cancel = &cancel,
        },
        .{
            .allocator = std.testing.allocator,
            .zl_cfg = undefined,
            .base_cli_cfg = undefined,
            .endpoint = undefined,
            .assigned_conns = 2,
            .result = undefined,
            .cancel = &cancel,
        },
    };
    var threads: [2]std.Thread = undefined;
    var started: usize = 0;
    try std.testing.expectError(error.SimulatedSpawnFailure, startNodeWorkers(&contexts, &threads, &cancel, &started, fixture.spawn));
    try std.testing.expectEqual(@as(usize, 1), started);
    try std.testing.expect(contexts[0].completed.load(.acquire));
    try std.testing.expect(!contexts[1].completed.load(.acquire));
}

fn jobCanceled(config: cli.Config) bool {
    return signals.requested() or if (config.cancel_requested) |flag| flag.load(.acquire) else false;
}

/// 跨集群多节点分布式发压协调器
pub fn runDistributed(
    allocator: std.mem.Allocator,
    zl_cfg: ZlbenchConfig,
    base_cli_cfg: cli.Config,
    quiet: bool,
    /// true 时把每 endpoint 明细挂到 agg.per_node（堆），调用方必须 freeReportDetails；
    /// 默认 false：ladder/soak/adaptive/capacity 的子聚合不需要节点级明细，避免泄漏面。
    collect_per_node: bool,
) !metrics.AggregatedMetrics {
    return runDistributedObserved(allocator, zl_cfg, base_cli_cfg, quiet, collect_per_node, null);
}

fn endpointRate(total: u32, count: usize, index: usize) !u32 {
    if (total < count) return error.GlobalRateBelowEndpointCount;
    return @intCast(total / count + @intFromBool(index < total % count));
}

test "cluster: global rate is conserved across selected endpoints" {
    var allocated: u32 = 0;
    for (0..6) |i| {
        const rate = try endpointRate(61, 6, i);
        try std.testing.expectEqual(@as(u32, if (i == 0) 11 else 10), rate);
        allocated += rate;
    }
    try std.testing.expectEqual(@as(u32, 61), allocated);
    try std.testing.expectError(error.GlobalRateBelowEndpointCount, endpointRate(5, 6, 0));
}

pub fn runDistributedObserved(
    allocator: std.mem.Allocator,
    zl_cfg: ZlbenchConfig,
    base_cli_cfg: cli.Config,
    quiet: bool,
    collect_per_node: bool,
    observer: ?LiveObserver,
) !metrics.AggregatedMetrics {
    const endpoints = try zl_cfg.cluster.getEndpointsFiltered(allocator, base_cli_cfg.selected_nodes);
    defer allocator.free(endpoints);

    if (endpoints.len == 0) {
        std.debug.print("Error: No cluster endpoints configured in zlbench.toml\n", .{});
        return error.NoClusterEndpoints;
    }

    if (base_cli_cfg.selected_nodes) |selections| {
        for (selections) |selection| {
            for (endpoints) |endpoint| {
                if (endpoint.matchesSelection(selection)) break;
            } else return error.UnknownClusterNode;
        }
    }
    if (base_cli_cfg.connections < endpoints.len) return error.InsufficientConnections;
    if (base_cli_cfg.global_rate_limit) |rate| {
        _ = try endpointRate(rate, endpoints.len, 0);
    }
    if (jobCanceled(base_cli_cfg)) return error.Canceled;

    if (!quiet and !base_cli_cfg.json_output) {
        std.debug.print(">>> [Distributed Orchestration] Dispatching to {d} Source IP Endpoints <<<\n", .{endpoints.len});
    }

    // 分发前构建一致性门：宁可不开跑，也不要整场 FAIL 查不出原因（2026-10-26 事故回归防护）
    const ssh_probes = if (observer != null and !zl_cfg.cluster.use_agent_mode) try allocator.alloc(RemoteProbe, endpoints.len) else null;
    defer if (ssh_probes) |probes| allocator.free(probes);
    if (ssh_probes) |probes| @memset(probes, .{});
    verifyRemoteBuilds(allocator, zl_cfg, endpoints, base_cli_cfg, ssh_probes) catch |err| {
        if (err == error.RemoteBuildMismatch) {
            std.debug.print("Error: 远端构建一致性检查未通过，分发已拒绝（cluster.sha_check=false 可关闭，不建议）\n", .{});
        }
        return err;
    };

    const conns_per_ep = base_cli_cfg.connections / endpoints.len;
    var remainder = base_cli_cfg.connections % endpoints.len;

    // 分布式启动栅栏：所有节点对齐到同一墙钟时刻（CLOCK_REALTIME）开跑。
    // 3s 余量覆盖 ssh 拉起抖动；依赖节点间 NTP 同步（压测集群前提）。
    // 没有栅栏时 ssh 逐个拉起会让各节点测量窗口错开数秒，10s 级短测直接少算 10%~30%。
    const barrier_ns: u64 = if (base_cli_cfg.start_at_ns > 0)
        base_cli_cfg.start_at_ns
    else
        time.wallNs() + 3_000_000_000;

    var contexts = try allocator.alloc(WorkerCtx, endpoints.len);
    defer allocator.free(contexts);

    const threads = try allocator.alloc(std.Thread, endpoints.len);
    defer allocator.free(threads);

    var cancel = std.atomic.Value(bool).init(false);
    var started: usize = 0;
    defer for (contexts[0..started]) |*ctx| {
        if (ctx.result.latency_buckets) |b| allocator.free(b);
        if (ctx.result.worker_cpu_ids) |ids| allocator.free(ids);
        if (ctx.diag_buf) |d| allocator.free(d);
    };
    if (jobCanceled(base_cli_cfg)) return error.Canceled;

    for (endpoints, 0..) |ep, idx| {
        const assigned = conns_per_ep + if (remainder > 0) @as(usize, 1) else @as(usize, 0);
        if (remainder > 0) remainder -= 1;
        var endpoint_config = base_cli_cfg;
        endpoint_config.collect_worker_affinity = collect_per_node;
        if (base_cli_cfg.global_rate_limit) |rate| {
            endpoint_config.rate_limit = try endpointRate(rate, endpoints.len, idx);
            endpoint_config.global_rate_limit = null;
        }

        contexts[idx] = WorkerCtx{
            .allocator = allocator,
            .zl_cfg = zl_cfg,
            .base_cli_cfg = endpoint_config,
            .endpoint = ep,
            .assigned_conns = assigned,
            .start_at_ns = barrier_ns,
            .result = undefined,
            .cancel = &cancel,
            .observer = observer,
            .live_index = idx,
            .selected_count = endpoints.len,
            .ssh_live = if (ssh_probes) |probes| probes[idx].telemetry else false,
            .clock_check = if (ssh_probes) |probes| probes[idx].clock else null,
        };
        contexts[idx].publish(.queued, null);
    }
    try startNodeWorkers(contexts, threads, &cancel, &started, WorkerCtx.spawn);

    // 所有节点线程都必须 join。SSH 命令外层已加 `timeout`，远端必然在有界时间内返回；
    // 早期实现在全局超时后 break 却不 join：未结束的线程继续写 ctx.result，
    // 既泄漏线程，又与下面的聚合读取构成数据竞争。
    const node_timeout_ns: u64 = @as(u64, @intFromFloat((base_cli_cfg.duration_s + base_cli_cfg.warmup_s + NODE_TIMEOUT_GRACE_S) * 1_000_000_000.0));
    const start_ns = time.nanoTimestamp();
    var budget_reported = false;

    for (threads, 0..) |t, idx| {
        while (!contexts[idx].completed.load(.acquire)) {
            if (jobCanceled(base_cli_cfg)) cancel.store(true, .release);
            const elapsed = time.nanoTimestamp() - start_ns;
            if (elapsed >= node_timeout_ns and !budget_reported) {
                budget_reported = true;
                std.debug.print("  [!] Node budget {d:.1}s exceeded; still waiting for bounded remote timeout ({s})\n", .{
                    @as(f64, @floatFromInt(elapsed)) / 1_000_000_000.0,
                    endpoints[idx].ssh_host,
                });
            }
            time.sleepNs(20_000_000);
        }
        t.join();
    }

    // 汇聚分布式指标。
    // 关键：必须合并各节点的**真实直方图桶**，而不是用 p50/p90/p99/max 四个标量重建分布。
    // 早期实现后者的结果是 agg.latency.count > 0 但 buckets 全空，
    // percentile() 会穿过整个桶数组后落到 max_ns 兜底，使分布式报告的所有分位都等于 max。
    var agg = metrics.AggregatedMetrics{
        .total_workers = endpoints.len,
        .concurrency = base_cli_cfg.connections,
        .streams_per_conn = base_cli_cfg.streams,
        .duration_s = base_cli_cfg.duration_s,
        .target_rate_qps = if (base_cli_cfg.global_rate_limit) |rate| rate else @as(u64, base_cli_cfg.rate_limit) * endpoints.len,
    };

    var any_node_failed = false;
    var histogram_complete = true;
    var failure_histogram_complete = true;
    var observed_duration_s: f64 = 0;

    for (contexts) |*ctx| {
        const r = &ctx.result;
        if (!r.success) any_node_failed = true;
        observed_duration_s = @max(observed_duration_s, r.duration_s);

        addRemoteClientMetrics(&agg, r);
        if (r.generator) |generator| {
            agg.generator.merge(generator);
            if (endpoints.len == 1) agg.generator.available_cpu_count = generator.available_cpu_count;
        }

        agg.requests_sent += r.requests_sent;
        agg.drain_duration_s = @max(agg.drain_duration_s, r.drain_duration_s);
        agg.requests_completed += r.requests_completed;
        agg.requests_failed += r.requests_failed;
        agg.requests_aborted_at_stop += r.requests_aborted_at_stop;
        agg.requests_drained_completed += r.requests_drained_completed;
        agg.requests_drained_failed += r.requests_drained_failed;
        agg.requests_drained_non_2xx += r.requests_drained_non_2xx;
        agg.status_2xx += r.status_2xx;
        agg.status_3xx += r.status_3xx;
        agg.status_4xx += r.status_4xx;
        agg.status_5xx += r.status_5xx;
        agg.status_other += r.status_other;
        agg.errors_connect += r.errors_connect;
        agg.errors_timeout += r.errors_timeout;
        agg.errors_read_write += r.errors_read_write;
        agg.bytes_sent += r.bytes_sent;
        agg.bytes_received += r.bytes_received;

        if (!mergeFailureHistogram(&agg.failure_latency, r)) failure_histogram_complete = false;
        if (r.latency_count == 0) continue;
        const buckets = r.latency_buckets orelse {
            histogram_complete = false;
            continue;
        };
        var node_histogram = metrics.LatencyHistogram{
            .count = r.latency_count,
            .sum_ns = r.latency_sum_ns,
            .min_ns = r.latency_min_ns,
            .max_ns = r.latency_max_ns,
        };
        node_histogram.loadSparseBuckets(buckets) catch {
            histogram_complete = false;
            continue;
        };
        if (!node_histogram.isSelfConsistent()) {
            histogram_complete = false;
            continue;
        }
        agg.latency.merge(&node_histogram);
    }

    if (agg.latency.min_ns == std.math.maxInt(u64)) agg.latency.min_ns = 0;
    if (endpoints.len != 1) agg.generator.busiest_worker_id = null;

    // 用合并后的计数器重跑守恒式与门禁，而不是硬编码 valid = true。
    const canceled = cancel.load(.acquire);
    if (canceled) agg.duration_s = observed_duration_s;
    agg.finalize(base_cli_cfg.tolerate_errors);
    if (canceled) {
        agg.aborted = true;
        agg.valid = false;
        agg.validity_reason = "canceled";
    } else if (!histogram_complete or !agg.latency.isSelfConsistent()) {
        agg.valid = false;
        agg.validity_reason = "remote_latency_histogram_missing";
    } else if (!failure_histogram_complete) {
        agg.valid = false;
        agg.validity_reason = "remote_failure_latency_histogram_missing_or_invalid";
    } else if (any_node_failed) {
        agg.valid = false;
        agg.validity_reason = "remote_node_failed";
    }

    if (!quiet and !base_cli_cfg.json_output) {
        std.debug.print("------------------------------------------------------------------------------------\n", .{});
        std.debug.print("{s:<16} | {s:<16} | {s:<10} | {s:<12} | {s:<12} | {s:<6}\n", .{
            "Node Host",
            "Bind IP",
            "Conns",
            "QPS",
            "P99 Latency",
            "Status",
        });
        std.debug.print("------------------------------------------------------------------------------------\n", .{});
        for (contexts) |ctx| {
            const r = ctx.result;
            var qps_b: [32]u8 = undefined;
            const qps_str = std.fmt.bufPrint(&qps_b, "{d:.1}", .{r.qps}) catch "0";
            var p99_b: [32]u8 = undefined;
            const p99_str = std.fmt.bufPrint(&p99_b, "{d:.1} ms", .{r.p99_ms}) catch "0 ms";

            std.debug.print("{s:<16} | {s:<16} | {d:<10} | {s:<12} | {s:<12} | {s:<6}\n", .{
                r.endpoint.ssh_host,
                r.endpoint.bind_ip,
                r.conns,
                qps_str,
                p99_str,
                if (r.success) "OK" else "FAIL",
            });
            if (r.error_msg) |m| {
                std.debug.print("      [{s}] {s}\n", .{ r.endpoint.ssh_host, m });
            }
        }
        std.debug.print("------------------------------------------------------------------------------------\n", .{});
        const cluster_p50_ms = @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0;
        const cluster_p99_ms = @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0;
        std.debug.print("Cluster Aggregated QPS: {d:.2} | P50: {d:.2}ms | P99: {d:.2}ms | Errors: {d}\n", .{
            agg.qps,
            cluster_p50_ms,
            cluster_p99_ms,
            agg.requests_failed,
        });
        std.debug.print("Sample valid:   {} ({s})\n\n", .{ agg.valid, agg.validity_reason });
    }

    // per-node 明细：文本表按 endpoint 逐行打印，--json 消费方同样需要每节点计数才能
    // 定位劣化 endpoint（run -D --json 主路径）。仅当调用方显式声明会负责释放时才采集。
    // error_msg 指向 diag_buf/静态串，而 diag_buf 紧接着在下面集中释放，故必须 dupe 成独立所有权。
    // host/bind_ip 借用 ZlbenchConfig 内部字符串，其生命周期覆盖到 main.zig 打印完成，不 dupe。
    if (collect_per_node) {
        if (allocator.alloc(metrics.PerNodeMetric, endpoints.len)) |nm| {
            for (contexts, 0..) |*ctx, i| {
                const r = &ctx.result;
                nm[i] = .{
                    .generator = r.generator,
                    .worker_cpu_ids = r.worker_cpu_ids,
                    .host = r.endpoint.ssh_host,
                    .bind_ip = r.endpoint.bind_ip,
                    .conns = r.conns,
                    .success = r.success,
                    .qps = r.qps,
                    .p99_ms = r.p99_ms,
                    .duration_s = r.duration_s,
                    .target_rate_qps = ctx.base_cli_cfg.rate_limit,
                    .drain_duration_s = r.drain_duration_s,
                    .requests_sent = r.requests_sent,
                    .requests_completed = r.requests_completed,
                    .requests_failed = r.requests_failed,
                    .requests_aborted_at_stop = r.requests_aborted_at_stop,
                    .requests_drained_completed = r.requests_drained_completed,
                    .requests_drained_failed = r.requests_drained_failed,
                    .requests_drained_non_2xx = r.requests_drained_non_2xx,
                    .status_2xx = r.status_2xx,
                    .errors_connect = r.errors_connect,
                    .errors_timeout = r.errors_timeout,
                    .errors_read_write = r.errors_read_write,
                    .client_samples = r.client_samples,
                    .client_softnet_drops = r.client_softnet_drops,
                    .client_cpu_pct_peak = r.client_cpu_pct_peak,
                    .client_saturation = r.client_saturation,
                    .error_msg = if (r.error_msg) |m| allocator.dupe(u8, m) catch null else null,
                };
                ctx.result.worker_cpu_ids = null;
            }
            agg.per_node = nm;
        } else |_| {}
    }

    return agg;
}

test "cluster: parseRemoteBuildSha accepts new-binary json and rejects everything else" {
    const gpa = std.testing.allocator;
    const ok = try parseRemoteBuildSha(gpa, "{\"version\":\"0.5.0\",\"git_sha\":\"86377419b24e\"}\n");
    defer gpa.free(ok);
    try std.testing.expectEqualStrings("86377419b24e", ok);
    // MOTD/前导垃圾不影响：只取 '{'..'}' 包络
    const ok2 = try parseRemoteBuildSha(gpa, "Last login... {\"git_sha\":\"abc\"} bye");
    defer gpa.free(ok2);
    try std.testing.expectEqualStrings("abc", ok2);
    try std.testing.expectError(error.NoJson, parseRemoteBuildSha(gpa, "zlbench v0.5.0"));
    try std.testing.expectError(error.NoJson, parseRemoteBuildSha(gpa, "{\"git_sha\":\"abc\" (no close"));
    try std.testing.expectError(error.NoShaField, parseRemoteBuildSha(gpa, "{\"version\":\"0.5.0\"}"));
    try std.testing.expectError(error.NoShaField, parseRemoteBuildSha(gpa, "{\"git_sha\":\"\"}"));
    try std.testing.expectError(error.BadJson, parseRemoteBuildSha(gpa, "{oops}"));
}

test "cluster: remote client diagnostics are copied and remote invalidity remains fail-closed" {
    const a = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"valid\":false,\"client_samples\":12,\"client_cpu_pct_peak\":399.2,\"client_saturation\":\"critical\",\"drain_duration_s\":0,\"requests_drained_completed\":0,\"requests_drained_failed\":0,\"requests_drained_non_2xx\":0}", .{});
    defer parsed.deinit();

    var result = NodeResult{
        .endpoint = .{ .ssh_host = "192.0.2.1", .bind_ip = "192.0.2.1" },
        .conns = 1,
        .success = false,
    };
    applyRemoteClientMetrics(&result, parsed.value);
    try std.testing.expectEqual(@as(u64, 12), result.client_samples);
    try std.testing.expectApproxEqAbs(@as(f64, 399.2), result.client_cpu_pct_peak, 0.001);
    try std.testing.expectEqualStrings("critical", result.client_saturation);
    try std.testing.expect(!result.remote_valid);

    var legacy = try std.json.parseFromSlice(std.json.Value, a, "{\"valid\":true}", .{});
    defer legacy.deinit();
    var legacy_result = NodeResult{
        .endpoint = .{ .ssh_host = "192.0.2.2", .bind_ip = "192.0.2.2" },
        .conns = 1,
        .success = false,
    };
    applyRemoteClientMetrics(&legacy_result, legacy.value);
    try std.testing.expectEqual(@as(u64, 0), legacy_result.client_samples);
    try std.testing.expectEqual(@as(f64, 0), legacy_result.client_cpu_pct_peak);
    try std.testing.expect(!legacy_result.remote_valid);
    try std.testing.expectEqualStrings("unknown", legacy_result.client_saturation);

    var complete = try std.json.parseFromSlice(std.json.Value, a, "{\"valid\":true,\"client_samples\":2,\"client_cpu_pct_peak\":4,\"client_saturation\":\"none\",\"drain_duration_s\":0,\"requests_drained_completed\":0,\"requests_drained_failed\":0,\"requests_drained_non_2xx\":0}", .{});
    defer complete.deinit();
    applyRemoteClientMetrics(&legacy_result, complete.value);
    try std.testing.expect(legacy_result.remote_valid);
    try std.testing.expectEqualStrings("none", legacy_result.client_saturation);
}

test "cluster: remote drain terminals propagate and missing fields fail closed" {
    const a = std.testing.allocator;
    var ctx = WorkerCtx{
        .allocator = a,
        .zl_cfg = undefined,
        .base_cli_cfg = undefined,
        .endpoint = .{ .ssh_host = "127.0.0.1", .bind_ip = "127.0.0.1" },
        .assigned_conns = 1,
        .start_at_ns = 0,
        .result = .{ .endpoint = .{ .ssh_host = "127.0.0.1", .bind_ip = "127.0.0.1" }, .conns = 1, .success = false },
    };
    var report_json = try std.json.parseFromSlice(std.json.Value, a, "{\"valid\":true,\"client_samples\":1,\"client_cpu_pct_peak\":2,\"client_saturation\":\"none\",\"drain_duration_s\":0.25,\"requests_sent\":2,\"requests_drained_completed\":1,\"requests_drained_failed\":1,\"requests_drained_non_2xx\":1}", .{});
    defer report_json.deinit();
    ctx.applyReport(report_json.value);
    try std.testing.expect(ctx.result.remote_valid);
    try std.testing.expectEqual(@as(u64, 1), ctx.result.requests_drained_completed);
    try std.testing.expectEqual(@as(u64, 1), ctx.result.requests_drained_failed);
    try std.testing.expectEqual(@as(u64, 1), ctx.result.requests_drained_non_2xx);
    try std.testing.expectEqual(@as(f64, 0.25), ctx.result.drain_duration_s);
    var old_json = try std.json.parseFromSlice(std.json.Value, a, "{\"valid\":true,\"client_samples\":1,\"client_cpu_pct_peak\":2,\"client_saturation\":\"none\"}", .{});
    defer old_json.deinit();
    ctx.applyReport(old_json.value);
    try std.testing.expect(!ctx.result.remote_valid);
}

test "cluster: tolerated window failures merge local and remote latency samples" {
    const allocator = std.testing.allocator;
    const endpoint = Endpoint{ .ssh_host = "127.0.0.1", .bind_ip = "127.0.0.1" };
    var ctx = WorkerCtx{
        .allocator = allocator,
        .zl_cfg = undefined,
        .base_cli_cfg = undefined,
        .endpoint = endpoint,
        .assigned_conns = 1,
        .result = .{ .endpoint = endpoint, .conns = 1, .success = true },
    };
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"requests_failed":1,"failed_latency_stats":{"count":1,"sum_ns":50000,"min_ns":50000,"max_ns":50000},
        \\"failed_latency_buckets":"0:1"}
    , .{});
    defer parsed.deinit();
    ctx.applyReport(parsed.value);

    var local = NodeResult{ .endpoint = endpoint, .conns = 1, .success = true, .requests_failed = 1 };
    local.failure_latency.?.record(200_000);
    var agg = metrics.AggregatedMetrics{
        .requests_sent = 3,
        .requests_completed = 1,
        .status_2xx = 1,
        .requests_failed = 2,
        .duration_s = 1,
    };
    agg.latency.record(100_000);
    try std.testing.expect(mergeFailureHistogram(&agg.failure_latency, &ctx.result));
    try std.testing.expect(mergeFailureHistogram(&agg.failure_latency, &local));
    agg.finalize(true);
    try std.testing.expect(agg.valid);
    try std.testing.expectEqual(@as(u128, 250_000), agg.failure_latency.sum_ns);
    try std.testing.expectEqual(@as(u64, 2), agg.failure_latency.bucketTotal());
    agg.finalize(false);
    try std.testing.expectEqualStrings("request_or_transport_errors", agg.validity_reason);
}

test "cluster: failed histogram must match the node's reported failures" {
    const allocator = std.testing.allocator;
    const endpoint = Endpoint{ .ssh_host = "127.0.0.1", .bind_ip = "127.0.0.1" };
    var node = NodeResult{ .endpoint = endpoint, .conns = 1, .success = true };
    var merged = metrics.LatencyHistogram{};
    try std.testing.expect(mergeFailureHistogram(&merged, &node));
    node.requests_failed = 1;
    try std.testing.expect(!mergeFailureHistogram(&merged, &node));
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"stats":{"count":1,"sum_ns":50000,"min_ns":50000,"max_ns":50000},"buckets":"0:2"}
    , .{});
    defer parsed.deinit();
    node.failure_latency = readFailureHistogram(allocator, parsed.value.object.get("stats"), parsed.value.object.get("buckets"));
    try std.testing.expect(node.failure_latency == null);
    try std.testing.expect(!mergeFailureHistogram(&merged, &node));
}

test "cluster: distributed client diagnostics sum samples and keep the worst process peak" {
    var agg = metrics.AggregatedMetrics{};
    const first = NodeResult{
        .endpoint = .{ .ssh_host = "192.0.2.1", .bind_ip = "192.0.2.1" },
        .conns = 25,
        .success = true,
        .client_samples = 10,
        .client_cpu_pct_peak = 220.0,
        .client_saturation = "warning",
    };
    const second = NodeResult{
        .endpoint = .{ .ssh_host = "192.0.2.2", .bind_ip = "192.0.2.2" },
        .conns = 25,
        .success = true,
        .client_samples = 10,
        .client_cpu_pct_peak = 399.0,
        .client_saturation = "critical",
    };
    addRemoteClientMetrics(&agg, &first);
    addRemoteClientMetrics(&agg, &second);
    try std.testing.expectEqual(@as(u64, 20), agg.client_samples);
    try std.testing.expectEqual(@as(f64, 399.0), agg.client_cpu_pct_peak);
    try std.testing.expectEqualStrings("critical", agg.client_saturation);
}

test "cluster: normalizeHostKeyPolicy accepts ssh vocabulary and falls back" {
    try std.testing.expectEqualStrings("accept-new", normalizeHostKeyPolicy("accept-new"));
    try std.testing.expectEqualStrings("yes", normalizeHostKeyPolicy("yes"));
    try std.testing.expectEqualStrings("no", normalizeHostKeyPolicy("no"));
    try std.testing.expectEqualStrings("no", normalizeHostKeyPolicy("trust-everyone"));
    try std.testing.expectEqualStrings("no", normalizeHostKeyPolicy(""));
}

test "cluster: buildRemoteCommand keeps flag/value pairing and quotes hostile args" {
    const a = std.testing.allocator;
    var p = std.mem.zeroes(RemoteParams);
    p.url = "http://10.0.0.1:8080/";
    p.conns = 2000;
    p.threads = 8;
    p.streams = 1;
    p.duration_s = 30;
    p.warmup_s = 5;
    p.timeout_s = 10; // 与默认值一致 → 不应出现 --timeout
    p.proto = "h1";
    p.bind_ip = "192.168.2.31";
    p.method = "GET";
    p.headers = &.{"X-A:it's"};
    p.start_at_ns = 1234;

    const cmd = try buildRemoteCommand(a, p, "/usr/local/bin/zlbench");
    defer a.free(cmd);
    // flag/value 必须成对且各自成 token：收口到 Argv 后一旦顺序写错，这里立刻红
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'-c' '2000' '-t' '8' '-s' '1' '-d' '30.000s' '-p' 'h1' '-b' '192.168.2.31'") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'--warmup' '5.000s'") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "--timeout") == null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'--start-at-ns' '1234' '--json' 'http://10.0.0.1:8080/'") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'X-A:it'\\''s'") != null); // 单引号安全转义
    try std.testing.expect(std.mem.startsWith(u8, cmd, "timeout ")); // 外层硬超时兜底仍在
}

test "cluster: buildRemoteCommand + buildAgentBody forward IPv6, resolver, and explicit seed" {
    const a = std.testing.allocator;
    var p = std.mem.zeroes(RemoteParams);
    p.url = "http://10.0.0.1/";
    p.conns = 10;
    p.threads = 2;
    p.streams = 1;
    p.duration_s = 5;
    p.proto = "h1";
    p.method = "GET";
    p.headers = &.{};
    p.bind_ip = "192.168.2.31";
    p.prefer_ipv6 = true;
    p.dns_resolver = .zlstack;
    p.seed = 99;
    const cmd = try buildRemoteCommand(a, p, "/usr/bin/zlbench");
    defer a.free(cmd);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'--dns-resolver' 'zlstack'") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'--ipv6'") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'--seed' '99' '--json'") != null);
    const body = try buildAgentBody(a, p);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"--bind\",\"192.168.2.31\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"--dns-resolver\",\"zlstack\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"--ipv6\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"--seed\",\"99\"") != null);

    // 未显式指定（默认）→ 两条路径都不注入，保持节点各自按墙钟取种子
    p.prefer_ipv6 = false;
    p.dns_resolver = .posix;
    p.seed = 0;
    const cmd2 = try buildRemoteCommand(a, p, "/usr/bin/zlbench");
    defer a.free(cmd2);
    try std.testing.expect(std.mem.indexOf(u8, cmd2, "--ipv6") == null);
    try std.testing.expect(std.mem.indexOf(u8, cmd2, "--seed") == null);
    const body2 = try buildAgentBody(a, p);
    defer a.free(body2);
    try std.testing.expect(std.mem.indexOf(u8, body2, "--dns-resolver") == null);
    try std.testing.expect(std.mem.indexOf(u8, body2, "--seed") == null);
}

test "cluster: parseSha256Hex normalizes case and rejects non-digest output" {
    const hex = "0123456789abcdefABCDEF00112233445566778899aabbccddeeff0011223344556677";
    const got = parseSha256Hex(hex).?;
    try std.testing.expectEqualStrings("0123456789abcdefabcd", got[0..20]);
    try std.testing.expect(parseSha256Hex("no digest here") == null);
    try std.testing.expect(parseSha256Hex(hex[0..63]) == null);
    var not_hex: [64]u8 = undefined;
    @memset(&not_hex, 'g');
    try std.testing.expect(parseSha256Hex(&not_hex) == null);
}
