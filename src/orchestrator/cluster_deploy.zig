//! 集群拓扑状态检查、VIP 校验与 SHA256 校验的二进制部署。
const std = @import("std");
const config_mod = @import("../config/config.zig");
const address = @import("../proto/address.zig");
const time = @import("../stats/time.zig");
const remote_exec = @import("remote_exec.zig");
const os_paths = @import("../os_paths.zig");

pub const ZlbenchConfig = config_mod.ZlbenchConfig;
const execSsh = remote_exec.execSsh;

fn printStderr(comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    var written: usize = 0;
    while (written < s.len) {
        const n = std.c.write(2, s[written..].ptr, s.len - written);
        if (n <= 0) break;
        written += @intCast(n);
    }
}

/// 生成 P3-1 报告用的发压节点描述：单机返回 "local"，分布式返回去重后的
/// 逗号分隔 ssh_host 列表（同一主机的多个 VIP 只记一次）。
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
pub fn hasAddress(output: []const u8, addr_text: []const u8) bool {
    const want = address.parseIpLiteral(addr_text, 0) orelse
        return std.mem.indexOf(u8, output, addr_text) != null;
    var it = std.mem.tokenizeAny(u8, output, " \t\r\n");
    while (it.next()) |tok| {
        const slash = std.mem.indexOfScalar(u8, tok, '/') orelse continue;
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

/// 检查集群节点连通性、zlbench 版本与 VIP 绑定状态
pub fn runClusterStatus(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig) !void {
    printStderr("====================================================================================\n", .{});
    printStderr("ZLBench Cluster Topology & Health Matrix\n", .{});
    printStderr("====================================================================================\n", .{});
    printStderr("{s:<16} | {s:<10} | {s:<20} | {s:<22} | {s:<8}\n", .{
        "Node Host",
        "SSH Probe",
        "zlbench Version",
        "Configured VIPs",
        "Status",
    });
    printStderr("------------------------------------------------------------------------------------\n", .{});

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
            printStderr("SSH to {s} error: {}\n", .{ host, err });
            printStderr("{s:<16} | {s:<10} | {s:<20} | {s:<22} | {s:<8}\n", .{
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

        var vips_ok = true;
        var vip_count: usize = 1;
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

        printStderr("{s:<16} | {s:<10} | {s:<20} | {s:<22} | {s:<8}\n", .{
            host,
            probe_str,
            ver_str,
            vip_str,
            if (is_ready and vips_ok) "READY" else "NOT_READY",
        });
    }

    printStderr("====================================================================================\n", .{});
    printStderr("Cluster Summary: {d}/{d} Nodes Ready | {d} Total Active Source IPs\n", .{
        ready_nodes,
        total_nodes,
        total_vips,
    });
    printStderr("====================================================================================\n", .{});
}

pub fn parseSha256Hex(text: []const u8) ?[64]u8 {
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
        .argv = &.{ os_paths.bin_sha256sum, path },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return null;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return null;
    return parseSha256Hex(res.stdout);
}

fn remoteSha256(allocator: std.mem.Allocator, bind_ip: ?[]const u8, host: []const u8, remote_bin: []const u8) ?[64]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(allocator);
    buf.appendSlice(allocator, "sha256sum") catch return null;
    remote_exec.appendShellArg(&buf, allocator, remote_bin) catch return null;
    buf.appendSlice(allocator, " 2>/dev/null || echo MISSING") catch return null;
    const res = execSsh(allocator, bind_ip, host, buf.items, .{}) catch return null;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    return parseSha256Hex(res.stdout);
}

/// 同步本地二进制至集群发压机节点并做 SHA256 内容校验。
pub fn runClusterDeploy(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, opt_local_bin: ?[]const u8) !void {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const local_bin = opt_local_bin orelse blk: {
        if (std.Io.Dir.cwd().statFile(io, "./zig-out/bin/zlbench", .{})) |_| {
            break :blk "./zig-out/bin/zlbench";
        } else |_| {}
        if (std.Io.Dir.cwd().statFile(io, zl_cfg.cluster.remote_bin, .{})) |_| {
            break :blk zl_cfg.cluster.remote_bin;
        } else |_| {}
        printStderr("Error: cannot find compiled 'zlbench' binary to deploy. Run 'zig build -Doptimize=ReleaseFast' first.\n", .{});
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

    _ = std.Io.Dir.cwd().statFile(io, local_bin, .{}) catch {
        printStderr("Error: 分发源不可读：'{s}'（cluster deploy 的可选参数是本地二进制路径）\n", .{local_bin});
        std.process.exit(1);
    };

    const local_hash: ?[64]u8 = sha256OfLocal(allocator, io, local_bin);
    if (local_hash == null) {
        printStderr("  [!] WARN: cannot compute local sha256; deploy cannot be content-verified\n", .{});
    }

    printStderr(">>> Deploying '{s}' to {d} cluster nodes...\n", .{ local_bin, hosts.len });

    var deployed: usize = 0;
    var up_to_date: usize = 0;
    var failed: usize = 0;

    for (hosts) |host| {
        if (local_hash) |lh| {
            if (remoteSha256(allocator, zl_cfg.cluster.bind_ip, host, zl_cfg.cluster.remote_bin)) |rh| {
                if (std.mem.eql(u8, &lh, &rh)) {
                    printStderr("  [=] {s}: already up to date (sha256 verified)\n", .{host});
                    up_to_date += 1;
                    continue;
                }
            }
        }

        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(allocator);

        try argv.append(allocator, os_paths.bin_scp);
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
        var hk_buf: [40]u8 = undefined;
        const hk_arg = std.fmt.bufPrint(&hk_buf, "StrictHostKeyChecking={s}", .{remote_exec.normalizeHostKeyPolicy(zl_cfg.cluster.host_key_policy)}) catch "StrictHostKeyChecking=accept-new";
        try argv.append(allocator, hk_arg);
        try argv.append(allocator, local_bin);

        var dest_buf: [128]u8 = undefined;
        const dest = try std.fmt.bufPrint(&dest_buf, "{s}:/usr/local/bin/zlbench", .{host});
        try argv.append(allocator, dest);

        const res = std.process.run(allocator, io, .{ .argv = argv.items }) catch |err| {
            printStderr("  [x] Failed to deploy to {s}: {}\n", .{ host, err });
            failed += 1;
            continue;
        };
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        if (res.term != .exited or res.term.exited != 0) {
            printStderr("  [x] SCP to {s} failed (term: {any}, stderr: {s})\n", .{ host, res.term, res.stderr });
            const err_low = if (res.stderr.len > 0) res.stderr else "";
            if (std.mem.indexOf(u8, err_low, "dest open") != null or
                std.mem.indexOf(u8, err_low, "Text file busy") != null)
            {
                printStderr("      提示：远端 '{s}' 写不进去。最可能是它正在被执行——先停掉远端 zlbench agent/ui 再重新 deploy；其次排查目标目录可写性（只读挂载/权限）。\n", .{zl_cfg.cluster.remote_bin});
            } else if (std.mem.indexOf(u8, err_low, "Permission denied") != null or
                std.mem.indexOf(u8, err_low, "No space left") != null)
            {
                printStderr("      提示：远端账号无权写入目标路径，或磁盘已满（检查 remote_bin 路径与 df）。\n", .{});
            }
            failed += 1;
            continue;
        }

        if (local_hash) |lh| {
            const rh = remoteSha256(allocator, zl_cfg.cluster.bind_ip, host, zl_cfg.cluster.remote_bin) orelse {
                printStderr("  [x] {s}: copied but remote sha256 unavailable — refusing to trust deploy\n", .{host});
                failed += 1;
                continue;
            };
            if (!std.mem.eql(u8, &lh, &rh)) {
                printStderr("  [x] {s}: sha256 mismatch after copy (local != remote); deploy rejected\n", .{host});
                failed += 1;
                continue;
            }
            printStderr("  [+] {s}: deployed and content-verified (sha256 match)\n", .{host});
        } else {
            printStderr("  [+] {s}: deployed (unverified)\n", .{host});
        }
        deployed += 1;
    }

    printStderr("Deploy summary: {d} deployed, {d} up-to-date, {d} failed\n", .{ deployed, up_to_date, failed });
    if (failed > 0) return error.ClusterDeployFailed;
}

test "cluster_deploy: hasAddress compares binary addresses, not substrings" {
    const out =
        \\2: eth0    inet 10.0.0.10/24 brd 10.0.0.255 scope global eth0
        \\2: eth0    inet 10.0.0.11/32 scope global eth0
        \\3: eth1    inet6 2001:db8::1/64 scope global
        \\
    ;
    try std.testing.expect(!hasAddress(out, "10.0.0.1"));
    try std.testing.expect(hasAddress(out, "10.0.0.10"));
    try std.testing.expect(hasAddress(out, "10.0.0.11"));
    try std.testing.expect(!hasAddress(out, "10.0.0.12"));
    try std.testing.expect(hasAddress(out, "2001:db8::1"));
    try std.testing.expect(hasAddress(out, "2001:0db8:0000:0000:0000:0000:0000:0001"));
    try std.testing.expect(!hasAddress(out, "2001:db8::2"));
    try std.testing.expect(!hasAddress(out, "::1"));
}
