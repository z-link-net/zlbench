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
    endpoint: Endpoint,
    conns: usize,
    success: bool,
    qps: f64 = 0.0,
    mb_s: f64 = 0.0,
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
    /// 远端自报的 valid；聚合阶段与本地守恒检查取 AND
    remote_valid: bool = false,
    /// 远端进程客户端资源采样。CPU 百分比为进程占用，100 表示占满一核。
    client_samples: u64 = 0,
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
    seed: u64,

    fn from(cfg: cli.Config, bind_ip: []const u8, conns: usize, threads: usize, start_at_ns: u64) RemoteParams {
        return .{
            .url = cfg.raw_url,
            .conns = conns,
            .threads = threads,
            .streams = cfg.streams,
            .duration_s = cfg.duration_s,
            .warmup_s = cfg.warmup_s,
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
    if (p.warmup_s > 0.0) {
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
    if (p.seed > 0) {
        try argv.add("--seed");
        try argv.addFmt("{d}", .{p.seed});
    }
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

    try buf.appendSlice(allocator, ",\"extra_args\":[");
    var first = true;
    if (p.warmup_s > 0.0) {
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
    const start = std.mem.indexOfScalar(u8, json_text, '{') orelse return error.NoJson;
    const end = std.mem.lastIndexOfScalar(u8, json_text, '}') orelse return error.NoJson;
    if (end < start) return error.NoJson;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_text[start .. end + 1], .{}) catch return error.BadJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.BadJson;
    const v = parsed.value.object.get("git_sha") orelse return error.NoShaField;
    if (v != .string or v.string.len == 0) return error.NoShaField;
    return allocator.dupe(u8, v.string);
}

var sha_gate_passed = false;

/// 分发前构建一致性门（fail-closed）。
/// 教训（2026-10-26）：远端旧二进制与控制机版本字符串相同（v0.5.0）却拒绝 --start-at-ns，
/// cluster status 显示 READY，分发整场 FAIL 且无原因——版本字符串不可信，唯一可信标识是构建 sha。
/// 按 ssh_host 去重探测；进程级记忆，ladder/soak 每步分发不重复付 ssh 开销。
pub fn verifyRemoteBuilds(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, endpoints: []const Endpoint) !void {
    if (!zl_cfg.cluster.sha_check or sha_gate_passed) return;
    const local_sha = build_options.git_sha;
    if (std.mem.eql(u8, local_sha, "unknown")) {
        std.debug.print("  [!] 本地构建无 git_sha（dev 树），跳过远端一致性门\n", .{});
        return;
    }
    var probed: std.ArrayListUnmanaged([]const u8) = .empty;
    defer probed.deinit(allocator);
    var mismatch = false;
    for (endpoints) |ep| {
        var dup = false;
        for (probed.items) |h| {
            if (std.mem.eql(u8, h, ep.ssh_host)) dup = true;
        }
        if (dup) continue;
        try probed.append(allocator, ep.ssh_host);

        var cmd: std.ArrayListUnmanaged(u8) = .empty;
        defer cmd.deinit(allocator);
        cmd.appendSlice(allocator, "timeout 15 ") catch return error.OutOfMemory;
        appendShellArg(&cmd, allocator, zl_cfg.cluster.remote_bin) catch return;
        cmd.appendSlice(allocator, " version --json") catch return error.OutOfMemory;

        const res = execSsh(allocator, zl_cfg.cluster.bind_ip, ep.ssh_host, cmd.items, .{ .host_key_policy = zl_cfg.cluster.host_key_policy }) catch {
            std.debug.print("  [!] {s}: 远端版本探测失败（ssh 不通/超时），先跑 'zlbench cluster deploy' 或检查节点\n", .{ep.ssh_host});
            mismatch = true;
            continue;
        };
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        const remote_sha = parseRemoteBuildSha(allocator, res.stdout) catch {
            std.debug.print("  [!] {s}: 远端构建信息不可用（旧二进制不支持 version --json？）—— 先跑 'zlbench cluster deploy' 同步\n", .{ep.ssh_host});
            mismatch = true;
            continue;
        };
        defer allocator.free(remote_sha);
        if (!std.mem.eql(u8, remote_sha, local_sha)) {
            std.debug.print("  [!] {s}: 远端构建 {s} != 本地 {s}，先跑 'zlbench cluster deploy'\n", .{ ep.ssh_host, remote_sha, local_sha });
            mismatch = true;
        }
    }
    if (mismatch) return error.RemoteBuildMismatch;
    sha_gate_passed = true;
}

/// 分布式执行工作上下文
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

    pub fn run(self: *WorkerCtx) void {
        defer self.completed.store(true, .release);

        self.result = NodeResult{
            .endpoint = self.endpoint,
            .conns = self.assigned_conns,
            .success = false,
        };

        // fail-closed：URL 含 shell 元字符时拒绝远程执行，防止命令注入
        if (!isSafeUrlForShell(self.base_cli_cfg.raw_url)) {
            self.result.error_msg = "unsafe url rejected (shell metachar)";
            return;
        }

        // P1-5: Agent 模式——通过 HTTP RPC 分发到常驻 Agent daemon
        if (self.zl_cfg.cluster.use_agent_mode) {
            self.runViaAgent();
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
        const remote_cmd = buildRemoteCommand(self.allocator, params, self.zl_cfg.cluster.remote_bin) catch {
            self.result.error_msg = "remote command build failed";
            return;
        };
        defer self.allocator.free(remote_cmd);

        const res = execSsh(self.allocator, self.zl_cfg.cluster.bind_ip, self.endpoint.ssh_host, remote_cmd, .{ .host_key_policy = self.zl_cfg.cluster.host_key_policy }) catch |err| {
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
        if (root.object.get("qps")) |q| {
            if (q == .float) self.result.qps = q.float;
            if (q == .integer) self.result.qps = @as(f64, @floatFromInt(q.integer));
        }
        if (root.object.get("throughput_mb_s")) |mb| {
            if (mb == .float) self.result.mb_s = mb.float;
            if (mb == .integer) self.result.mb_s = @as(f64, @floatFromInt(mb.integer));
        }
        if (root.object.get("drain_duration_s")) |v| {
            if (v == .float and std.math.isFinite(v.float) and v.float >= 0) self.result.drain_duration_s = v.float;
            if (v == .integer and v.integer >= 0) self.result.drain_duration_s = @floatFromInt(v.integer);
        }
        if (root.object.get("requests_sent")) |v| {
            if (v == .integer) self.result.requests_sent = @intCast(v.integer);
        }
        if (root.object.get("requests_completed")) |v| {
            if (v == .integer) self.result.requests_completed = @intCast(v.integer);
        }
        if (root.object.get("requests_failed")) |v| {
            if (v == .integer) self.result.requests_failed = @intCast(v.integer);
        }
        if (root.object.get("status_2xx")) |v| {
            if (v == .integer) self.result.status_2xx = @intCast(v.integer);
        }
        if (root.object.get("status_3xx")) |v| {
            if (v == .integer) self.result.status_3xx = @intCast(v.integer);
        }
        if (root.object.get("status_4xx")) |v| {
            if (v == .integer) self.result.status_4xx = @intCast(v.integer);
        }
        if (root.object.get("status_5xx")) |v| {
            if (v == .integer) self.result.status_5xx = @intCast(v.integer);
        }
        if (root.object.get("errors_connect")) |v| {
            if (v == .integer) self.result.errors_connect = @intCast(v.integer);
        }
        if (root.object.get("errors_timeout")) |v| {
            if (v == .integer) self.result.errors_timeout = @intCast(v.integer);
        }
        if (root.object.get("errors_read_write")) |v| {
            if (v == .integer) self.result.errors_read_write = @intCast(v.integer);
        }
        if (root.object.get("requests_aborted_at_stop")) |v| {
            if (v == .integer) self.result.requests_aborted_at_stop = @intCast(v.integer);
        }
        if (root.object.get("requests_drained_completed")) |v| {
            if (v == .integer and v.integer >= 0) self.result.requests_drained_completed = @intCast(v.integer);
        }
        if (root.object.get("requests_drained_failed")) |v| {
            if (v == .integer and v.integer >= 0) self.result.requests_drained_failed = @intCast(v.integer);
        }
        if (root.object.get("requests_drained_non_2xx")) |v| {
            if (v == .integer and v.integer >= 0) self.result.requests_drained_non_2xx = @intCast(v.integer);
        }
        if (root.object.get("bytes_sent")) |v| {
            if (v == .integer) self.result.bytes_sent = @intCast(v.integer);
        }
        if (root.object.get("bytes_received")) |v| {
            if (v == .integer) self.result.bytes_received = @intCast(v.integer);
        }

        // 直方图原始分布：必须 dupe（parsed 随后 deinit），缺失时聚合阶段 fail-closed
        if (root.object.get("latency_buckets")) |v| {
            if (v == .string and v.string.len > 0) {
                self.result.latency_buckets = self.allocator.dupe(u8, v.string) catch null;
            }
        }
        if (root.object.get("latency_stats")) |v| {
            if (v == .object) {
                if (v.object.get("count")) |c| {
                    if (c == .integer) self.result.latency_count = @intCast(c.integer);
                }
                if (v.object.get("min_ns")) |c| {
                    if (c == .integer) self.result.latency_min_ns = @intCast(c.integer);
                }
                if (v.object.get("max_ns")) |c| {
                    if (c == .integer) self.result.latency_max_ns = @intCast(c.integer);
                }
                if (v.object.get("sum_ns")) |c| {
                    if (c == .integer) self.result.latency_sum_ns = @intCast(c.integer);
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
    }

    /// P1-5: 通过 Agent HTTP RPC 分发任务（替代 SSH）
    fn runViaAgent(self: *WorkerCtx) void {
        const c = @cImport({
            @cInclude("sys/socket.h");
            @cInclude("netinet/in.h");
            @cInclude("arpa/inet.h");
            @cInclude("unistd.h");
            @cInclude("netdb.h");
        });

        const port = self.zl_cfg.cluster.agent_port;
        var host_buf: [128]u8 = undefined;
        const host_z = std.fmt.bufPrintZ(&host_buf, "{s}", .{self.endpoint.ssh_host}) catch return;

        // DNS 解析
        var hints = std.mem.zeroes(c.addrinfo);
        hints.ai_family = c.AF_UNSPEC;
        hints.ai_socktype = c.SOCK_STREAM;
        var port_buf: [16]u8 = undefined;
        const port_str = std.fmt.bufPrintZ(&port_buf, "{d}", .{port}) catch "9091";
        var addr_list: ?*c.addrinfo = null;
        if (c.getaddrinfo(host_z.ptr, port_str.ptr, &hints, &addr_list) != 0) return;
        defer if (addr_list) |a| c.freeaddrinfo(a);
        const ai = addr_list orelse return;

        const sock_fd = c.socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol);
        if (sock_fd < 0) return;
        defer _ = c.close(sock_fd);

        // 连接超时 10s
        const tv = c.struct_timeval{ .tv_sec = 10, .tv_usec = 0 };
        _ = c.setsockopt(sock_fd, c.SOL_SOCKET, c.SO_RCVTIMEO, &tv, @sizeOf(c.struct_timeval));
        _ = c.setsockopt(sock_fd, c.SOL_SOCKET, c.SO_SNDTIMEO, &tv, @sizeOf(c.struct_timeval));

        if (c.connect(sock_fd, ai.ai_addr, ai.ai_addrlen) != 0) return;

        // 构造 JSON body（与 SSH 模式共用 RemoteParams，避免两套参数白名单漂移）
        const params = RemoteParams.from(
            self.base_cli_cfg,
            self.endpoint.bind_ip,
            self.assigned_conns,
            @max(1, @min(self.base_cli_cfg.threads, self.assigned_conns)),
            self.start_at_ns,
        );
        const body = buildAgentBody(self.allocator, params) catch {
            self.result.error_msg = "agent body build failed";
            return;
        };
        defer self.allocator.free(body);

        const http_req = std.fmt.allocPrint(
            self.allocator,
            "POST /agent/v1/task/dispatch HTTP/1.1\r\nHost: {s}:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ self.endpoint.ssh_host, port, body.len, body },
        ) catch {
            self.result.error_msg = "agent request build failed";
            return;
        };
        defer self.allocator.free(http_req);

        _ = c.send(sock_fd, http_req.ptr, http_req.len, 0);

        // 读取响应（202 Accepted）——响应带 Content-Length，单次 recv 收不齐必须循环读
        var resp_buf: [8192]u8 = undefined;
        const resp = http_request.readResponse(sock_fd, &resp_buf) catch {
            self.result.error_msg = "agent dispatch: 无响应（端口未监听/超时）";
            return;
        };

        // 检查是否 202
        if (std.mem.indexOf(u8, resp, "202") == null) {
            const head = std.mem.trim(u8, resp[0..@min(resp.len, 160)], "\r\n ");
            self.diag_buf = std.fmt.allocPrint(self.allocator, "agent dispatch 被拒: {s}", .{head}) catch null;
            self.result.error_msg = self.diag_buf;
            return;
        }

        // 轮询 task/status 直到完成或超时
        const deadline_ns = time.nanoTimestamp() + @as(u64, @intFromFloat((self.base_cli_cfg.duration_s + NODE_TIMEOUT_GRACE_S) * 1_000_000_000.0));
        while (time.nanoTimestamp() < deadline_ns) {
            time.sleepNs(500_000_000); // 0.5s 轮询间隔

            // 重连查询
            const poll_fd = c.socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol);
            if (poll_fd < 0) continue;
            _ = c.setsockopt(poll_fd, c.SOL_SOCKET, c.SO_RCVTIMEO, &tv, @sizeOf(c.struct_timeval));
            _ = c.setsockopt(poll_fd, c.SOL_SOCKET, c.SO_SNDTIMEO, &tv, @sizeOf(c.struct_timeval));
            if (c.connect(poll_fd, ai.ai_addr, ai.ai_addrlen) != 0) {
                _ = c.close(poll_fd);
                continue;
            }

            const status_req = "GET /agent/v1/task/status HTTP/1.1\r\nHost: {s}:{d}\r\nConnection: close\r\n\r\n";
            _ = c.send(poll_fd, status_req.ptr, status_req.len, 0);

            // status 响应含完整 report（可达数百 KB），4KB 栈缓冲 + 单次 recv 都会截断——
            // 堆上 4MB 缓冲并循环收齐（评审 P1-4/P1-5 的编排侧一半）
            const poll_owned = self.allocator.alloc(u8, 4 * 1024 * 1024) catch {
                _ = c.close(poll_fd);
                continue;
            };
            defer self.allocator.free(poll_owned);
            const poll_data = http_request.readResponse(poll_fd, poll_owned) catch {
                _ = c.close(poll_fd);
                continue;
            };
            _ = c.close(poll_fd);

            // 解析 JSON 响应体
            const body_idx = std.mem.indexOf(u8, poll_data, "\r\n\r\n") orelse continue;
            const json_body = poll_data[body_idx + 4 ..];
            const json_start = std.mem.indexOfScalar(u8, json_body, '{') orelse continue;
            const json_end = std.mem.lastIndexOfScalar(u8, json_body, '}') orelse continue;
            if (json_end <= json_start) continue;

            var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, json_body[json_start .. json_end + 1], .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const obj = parsed.value.object;

            // 构建一致性（sha_check）：agent 自报 sha 与控制机不一致 = 协议可能不兼容，fail-closed
            if (self.zl_cfg.cluster.sha_check) {
                if (obj.get("git_sha")) |gs| {
                    if (gs == .string and !std.mem.eql(u8, gs.string, "unknown") and
                        !std.mem.eql(u8, gs.string, build_options.git_sha))
                    {
                        self.diag_buf = std.fmt.allocPrint(self.allocator, "agent 构建不一致: remote={s} local={s}，先跑 'zlbench cluster deploy'", .{ gs.string, build_options.git_sha }) catch null;
                        self.result.error_msg = self.diag_buf;
                        return;
                    }
                }
            }

            // 检查状态
            if (obj.get("status")) |s| {
                if (s == .string) {
                    if (std.mem.eql(u8, s.string, "COMPLETED") or std.mem.eql(u8, s.string, "FAILED")) {
                        // 优先使用完整报告（含 latency_buckets/latency_stats）；
                        // 旧版 Agent 不带 report 时只拿到 4 个标量，聚合阶段会
                        // fail-closed（remote_latency_histogram_missing）而不是输出假分位。
                        if (obj.get("report")) |rep| self.applyReport(rep);
                        const completed = std.mem.eql(u8, s.string, "COMPLETED");
                        self.result.success = completed and self.result.remote_valid;
                        if (!self.result.success and self.result.error_msg == null) {
                            self.result.error_msg = if (completed)
                                "agent 样本无效（remote_valid=false，远端自带 validity_reason 未透传）"
                            else
                                "agent 任务 FAILED（远端未回 report 或未达 SLA）";
                        }
                        return;
                    }
                }
            }
        }
        // 超时
        self.result.error_msg = "agent task timeout";
    }
};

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
    agg.client_cpu_pct_peak = @max(agg.client_cpu_pct_peak, result.client_cpu_pct_peak);
    if (std.mem.eql(u8, result.client_saturation, "critical")) {
        agg.client_saturation = "critical";
    } else if (std.mem.eql(u8, result.client_saturation, "warning") and
        !std.mem.eql(u8, agg.client_saturation, "critical")) {
        agg.client_saturation = "warning";
    }
}

/// 跨集群多节点分布式发压协调器
pub fn runDistributed(
    allocator: std.mem.Allocator,
    zl_cfg: ZlbenchConfig,
    base_cli_cfg: cli.Config,
    quiet: bool,
    /// true 时把每 endpoint 明细挂到 agg.per_node（堆），**调用方必须 freePerNode**；
    /// 默认 false：ladder/soak/adaptive/capacity 的子聚合不需要节点级明细，避免泄漏面。
    collect_per_node: bool,
) !metrics.AggregatedMetrics {
    const endpoints = try zl_cfg.cluster.getEndpointsFiltered(allocator, base_cli_cfg.selected_nodes);
    defer allocator.free(endpoints);

    if (endpoints.len == 0) {
        std.debug.print("Error: No cluster endpoints configured in zlbench.toml\n", .{});
        return error.NoClusterEndpoints;
    }

    if (!quiet and !base_cli_cfg.json_output) {
        std.debug.print(">>> [Distributed Orchestration] Dispatching to {d} Source IP Endpoints <<<\n", .{endpoints.len});
    }

    // 分发前构建一致性门：宁可不开跑，也不要整场 FAIL 查不出原因（2026-10-26 事故回归防护）
    verifyRemoteBuilds(allocator, zl_cfg, endpoints) catch |err| {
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

    var threads = try allocator.alloc(std.Thread, endpoints.len);
    defer allocator.free(threads);

    for (endpoints, 0..) |ep, idx| {
        const assigned = conns_per_ep + if (remainder > 0) @as(usize, 1) else @as(usize, 0);
        if (remainder > 0) remainder -= 1;

        contexts[idx] = WorkerCtx{
            .allocator = allocator,
            .zl_cfg = zl_cfg,
            .base_cli_cfg = base_cli_cfg,
            .endpoint = ep,
            .assigned_conns = assigned,
            .start_at_ns = barrier_ns,
            .result = undefined,
        };
        threads[idx] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&contexts[idx]});
    }

    // 所有节点线程都必须 join。SSH 命令外层已加 `timeout`，远端必然在有界时间内返回；
    // 早期实现在全局超时后 break 却不 join：未结束的线程继续写 ctx.result，
    // 既泄漏线程，又与下面的聚合读取构成数据竞争。
    const node_timeout_ns: u64 = @as(u64, @intFromFloat((base_cli_cfg.duration_s + base_cli_cfg.warmup_s + NODE_TIMEOUT_GRACE_S) * 1_000_000_000.0));
    const start_ns = time.nanoTimestamp();
    var budget_reported = false;

    for (threads, 0..) |t, idx| {
        const elapsed = time.nanoTimestamp() - start_ns;
        if (elapsed >= node_timeout_ns and !budget_reported) {
            budget_reported = true;
            std.debug.print("  [!] Node budget {d:.1}s exceeded; still waiting for bounded remote timeout ({s})\n", .{
                @as(f64, @floatFromInt(elapsed)) / 1_000_000_000.0,
                endpoints[idx].ssh_host,
            });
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
    };

    var any_node_failed = false;
    var histogram_complete = true;

    for (contexts) |*ctx| {
        const r = &ctx.result;
        if (!r.success) any_node_failed = true;

        addRemoteClientMetrics(&agg, r);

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

        if (r.latency_count == 0) continue;
        if (r.latency_buckets) |text| {
            agg.latency.loadSparseBuckets(text) catch {
                histogram_complete = false;
            };
        } else {
            // 旧版远端不输出桶：分位不可信，必须 fail-closed 而不是静默输出 max
            histogram_complete = false;
        }
        agg.latency.count += r.latency_count;
        agg.latency.sum_ns += r.latency_sum_ns;
        if (r.latency_min_ns > 0 and r.latency_min_ns < agg.latency.min_ns) agg.latency.min_ns = r.latency_min_ns;
        if (r.latency_max_ns > agg.latency.max_ns) agg.latency.max_ns = r.latency_max_ns;
    }

    if (agg.latency.min_ns == std.math.maxInt(u64)) agg.latency.min_ns = 0;

    // 用合并后的计数器重跑守恒式与门禁，而不是硬编码 valid = true。
    agg.finalize(base_cli_cfg.tolerate_errors);
    if (!histogram_complete or !agg.latency.isSelfConsistent()) {
        agg.valid = false;
        agg.validity_reason = "remote_latency_histogram_missing";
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
                    .host = r.endpoint.ssh_host,
                    .bind_ip = r.endpoint.bind_ip,
                    .conns = r.conns,
                    .success = r.success,
                    .qps = r.qps,
                    .p99_ms = r.p99_ms,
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
                    .client_cpu_pct_peak = r.client_cpu_pct_peak,
                    .client_saturation = r.client_saturation,
                    .error_msg = if (r.error_msg) |m| allocator.dupe(u8, m) catch null else null,
                };
            }
            agg.per_node = nm;
        } else |_| {}
    }

    // NodeResult.latency_buckets / diag_buf 是 dupe/allocPrint 出来的，聚合完成后集中释放
    for (contexts) |*ctx| {
        if (ctx.result.latency_buckets) |b| allocator.free(b);
        if (ctx.diag_buf) |d| allocator.free(d);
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
    var parsed = try std.json.parseFromSlice(std.json.Value, a,
        "{\"valid\":false,\"client_samples\":12,\"client_cpu_pct_peak\":399.2,\"client_saturation\":\"critical\",\"drain_duration_s\":0,\"requests_drained_completed\":0,\"requests_drained_failed\":0,\"requests_drained_non_2xx\":0}", .{});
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

    var complete = try std.json.parseFromSlice(std.json.Value, a,
        "{\"valid\":true,\"client_samples\":2,\"client_cpu_pct_peak\":4,\"client_saturation\":\"none\",\"drain_duration_s\":0,\"requests_drained_completed\":0,\"requests_drained_failed\":0,\"requests_drained_non_2xx\":0}", .{});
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
    var report_json = try std.json.parseFromSlice(std.json.Value, a,
        "{\"valid\":true,\"client_samples\":1,\"client_cpu_pct_peak\":2,\"client_saturation\":\"none\",\"drain_duration_s\":0.25,\"requests_sent\":2,\"requests_drained_completed\":1,\"requests_drained_failed\":1,\"requests_drained_non_2xx\":1}", .{});
    defer report_json.deinit();
    ctx.applyReport(report_json.value);
    try std.testing.expect(ctx.result.remote_valid);
    try std.testing.expectEqual(@as(u64, 1), ctx.result.requests_drained_completed);
    try std.testing.expectEqual(@as(u64, 1), ctx.result.requests_drained_failed);
    try std.testing.expectEqual(@as(u64, 1), ctx.result.requests_drained_non_2xx);
    try std.testing.expectEqual(@as(f64, 0.25), ctx.result.drain_duration_s);
    var old_json = try std.json.parseFromSlice(std.json.Value, a,
        "{\"valid\":true,\"client_samples\":1,\"client_cpu_pct_peak\":2,\"client_saturation\":\"none\"}", .{});
    defer old_json.deinit();
    ctx.applyReport(old_json.value);
    try std.testing.expect(!ctx.result.remote_valid);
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

test "cluster: buildRemoteCommand + buildAgentBody forward prefer_ipv6 and explicit seed" {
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
    p.prefer_ipv6 = true;
    p.seed = 99;
    const cmd = try buildRemoteCommand(a, p, "/usr/bin/zlbench");
    defer a.free(cmd);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'--ipv6'") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'--seed' '99' '--json'") != null);
    const body = try buildAgentBody(a, p);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"--ipv6\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"--seed\",\"99\"") != null);

    // 未显式指定（默认）→ 两条路径都不注入，保持节点各自按墙钟取种子
    p.prefer_ipv6 = false;
    p.seed = 0;
    const cmd2 = try buildRemoteCommand(a, p, "/usr/bin/zlbench");
    defer a.free(cmd2);
    try std.testing.expect(std.mem.indexOf(u8, cmd2, "--ipv6") == null);
    try std.testing.expect(std.mem.indexOf(u8, cmd2, "--seed") == null);
    const body2 = try buildAgentBody(a, p);
    defer a.free(body2);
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
