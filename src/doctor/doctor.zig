//! 环境体检：MTU、链路速率、NUMA 与 GPU 等硬件/系统检查。
const std = @import("std");
const os_paths = @import("../os_paths.zig");
pub const config_mod = @import("../config/config.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
pub const cluster = @import("../orchestrator/cluster.zig");
pub const metrics = @import("../stats/metrics.zig");

const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
});

pub const CheckStatus = enum {
    pass,
    warn,
    fail,

    pub fn toStr(self: CheckStatus) []const u8 {
        return switch (self) {
            .pass => "PASS",
            .warn => "WARN",
            .fail => "FAIL",
        };
    }
};

pub const CheckItem = struct {
    category: []const u8,
    name: []const u8,
    value: []const u8,
    status: CheckStatus,
    recommendation: ?[]const u8 = null,
};

fn readTrimFile(allocator: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const p_z = std.fmt.allocPrintSentinel(allocator, "{s}", .{path}, 0) catch return null;
    defer allocator.free(p_z);

    const fd = c.open(p_z.ptr, c.O_RDONLY);
    if (fd < 0) return null;
    defer _ = c.close(fd);

    var buf: [4096]u8 = undefined;
    const n = c.read(fd, &buf, buf.len);
    if (n <= 0) return null;
    const u_n: usize = @intCast(n);
    return allocator.dupe(u8, std.mem.trim(u8, buf[0..u_n], " \t\r\n")) catch null;
}

/// 执行单机本地环境与硬件诊断
pub fn runLocalDoctor(allocator: std.mem.Allocator, target_iface: ?[]const u8) ![]CheckItem {
    var items: std.ArrayListUnmanaged(CheckItem) = .empty;
    errdefer items.deinit(allocator);

    // 1. Linux Kernel 版本
    if (readTrimFile(allocator, os_paths.proc_sys_kernel_osrelease)) |rel| {
        var status: CheckStatus = .pass;
        var rec: ?[]const u8 = null;
        if (std.mem.startsWith(u8, rel, "3.") or std.mem.startsWith(u8, rel, "4.")) {
            status = .warn;
            rec = "Kernel < 5.15 may lack advanced AF_XDP/io_uring features";
        }
        try items.append(allocator, .{
            .category = "OS/Kernel",
            .name = "Linux Kernel Version",
            .value = rel,
            .status = status,
            .recommendation = rec,
        });
    }

    // 2. CPU 核心与 NUMA 拓扑
    const cpu_count = std.Thread.getCpuCount() catch 1;
    var cpu_buf: [32]u8 = undefined;
    const cpu_str = std.fmt.bufPrint(&cpu_buf, "{d} online cores", .{cpu_count}) catch "N/A";
    try items.append(allocator, .{
        .category = "CPU/NUMA",
        .name = "Available CPU Cores",
        .value = try allocator.dupe(u8, cpu_str),
        .status = if (cpu_count >= 4) .pass else .warn,
        .recommendation = if (cpu_count < 4) "Benchmark machine has < 4 cores; high load may cause CPU contention" else null,
    });

    if (readTrimFile(allocator, os_paths.sys_devices_system_node_online)) |numa_online| {
        const is_multi = std.mem.indexOfScalar(u8, numa_online, '-') != null or std.mem.indexOfScalar(u8, numa_online, ',') != null;
        try items.append(allocator, .{
            .category = "CPU/NUMA",
            .name = "NUMA Topology",
            .value = try std.fmt.allocPrint(allocator, "Nodes: {s}", .{numa_online}),
            .status = if (is_multi) .warn else .pass,
            .recommendation = if (is_multi) "Multi-NUMA detected. Ensure zlbench/SUT runs on same NUMA node as NIC via taskset/numactl" else null,
        });
    }

    // 3. 最大文件句柄上限 (nofile / ulimit -n)
    if (readTrimFile(allocator, os_paths.proc_self_limits)) |limits| {
        if (std.mem.indexOf(u8, limits, "Max open files")) |idx| {
            const line_end = std.mem.indexOfScalar(u8, limits[idx..], '\n') orelse limits[idx..].len;
            const line = limits[idx .. idx + line_end];
            var it = std.mem.tokenizeAny(u8, line, " \t");
            _ = it.next(); // "Max"
            _ = it.next(); // "open"
            _ = it.next(); // "files"
            const cur_s = it.next() orelse "";
            const cur_val = std.fmt.parseInt(u64, cur_s, 10) catch 0;
            var status: CheckStatus = .pass;
            var rec: ?[]const u8 = null;
            if (cur_val < 65536) {
                status = .fail;
                rec = "Run 'ulimit -n 1048576' or edit /etc/security/limits.conf to support C10k/C50k+ connections";
            } else if (cur_val < 500000) {
                status = .warn;
                rec = "Increase 'ulimit -n 1048576' for C100k+ high concurrency testing";
            }
            try items.append(allocator, .{
                .category = "System Limits",
                .name = "Max Open Files (ulimit -n)",
                .value = try allocator.dupe(u8, cur_s),
                .status = status,
                .recommendation = rec,
            });
        }
    }

    // 4. HugePages 大页内存
    if (readTrimFile(allocator, os_paths.sys_kernel_mm_hugepages_2mb)) |hp| {
        const hp_val = std.fmt.parseInt(u64, hp, 10) catch 0;
        var status: CheckStatus = .pass;
        var rec: ?[]const u8 = null;
        if (hp_val == 0) {
            status = .warn;
            rec = "Configure hugepages: 'sysctl -w vm.nr_hugepages=1024' (2GB memory) for DPDK/AF_XDP zero-copy";
        }
        try items.append(allocator, .{
            .category = "Memory/HugePages",
            .name = "2MB HugePages Allocated",
            .value = try std.fmt.allocPrint(allocator, "{d} pages ({d} MB)", .{ hp_val, hp_val * 2 }),
            .status = status,
            .recommendation = rec,
        });
    }

    // 5. TCP 内核调优参数
    if (readTrimFile(allocator, os_paths.proc_sys_net_ipv4_tcp_tw_reuse)) |tw| {
        const is_ok = std.mem.eql(u8, tw, "1") or std.mem.eql(u8, tw, "2");
        try items.append(allocator, .{
            .category = "TCP Stack",
            .name = "tcp_tw_reuse",
            .value = tw,
            .status = if (is_ok) .pass else .warn,
            .recommendation = if (!is_ok) "Set 'sysctl -w net.ipv4.tcp_tw_reuse=1' to quickly recycle TIME_WAIT sockets" else null,
        });
    }

    if (readTrimFile(allocator, os_paths.proc_sys_net_core_somaxconn)) |so| {
        const so_val = std.fmt.parseInt(u64, so, 10) catch 0;
        try items.append(allocator, .{
            .category = "TCP Stack",
            .name = "somaxconn (listen backlog)",
            .value = so,
            .status = if (so_val >= 4096) .pass else .warn,
            .recommendation = if (so_val < 4096) "Set 'sysctl -w net.core.somaxconn=65535' to avoid SYN drops under burst" else null,
        });
    }

    // 6. 网络接口 (NIC) 状态
    if (target_iface) |iface| {
        var if_path_buf: [256]u8 = undefined;

        // MTU
        const mtu_path = std.fmt.bufPrint(&if_path_buf, os_paths.sys_class_net_mtu_fmt, .{iface}) catch "";
        if (mtu_path.len > 0) {
            if (readTrimFile(allocator, mtu_path)) |mtu| {
                try items.append(allocator, .{
                    .category = "Network Interface",
                    .name = try std.fmt.allocPrint(allocator, "{s} MTU", .{iface}),
                    .value = mtu,
                    .status = .pass,
                    .recommendation = null,
                });
            }
        }

        // 链路速率
        const spd_path = std.fmt.bufPrint(&if_path_buf, os_paths.sys_class_net_speed_fmt, .{iface}) catch "";
        if (spd_path.len > 0) {
            if (readTrimFile(allocator, spd_path)) |spd| {
                const spd_val = std.fmt.parseInt(i64, spd, 10) catch -1;
                var val_str: []const u8 = spd;
                if (spd_val >= 1000) {
                    val_str = try std.fmt.allocPrint(allocator, "{d} Gbps", .{@divTrunc(spd_val, 1000)});
                } else if (spd_val > 0) {
                    val_str = try std.fmt.allocPrint(allocator, "{d} Mbps", .{spd_val});
                }
                try items.append(allocator, .{
                    .category = "Network Interface",
                    .name = try std.fmt.allocPrint(allocator, "{s} Link Speed", .{iface}),
                    .value = val_str,
                    .status = if (spd_val >= 10000) .pass else .warn,
                    .recommendation = if (spd_val < 10000) "10GbE+ NIC recommended for benchmark saturation without hardware bottlenecks" else null,
                });
            }
        }

        // 网卡 NUMA 节点
        const nic_numa_path = std.fmt.bufPrint(&if_path_buf, os_paths.sys_class_net_numa_fmt, .{iface}) catch "";
        if (nic_numa_path.len > 0) {
            if (readTrimFile(allocator, nic_numa_path)) |node| {
                try items.append(allocator, .{
                    .category = "Network Interface",
                    .name = try std.fmt.allocPrint(allocator, "{s} NUMA Affinity", .{iface}),
                    .value = try std.fmt.allocPrint(allocator, "Node {s}", .{node}),
                    .status = .pass,
                    .recommendation = null,
                });
            }
        }

        // P2-10: NIC 驱动与固件信息
        const nic_driver_path = std.fmt.bufPrint(&if_path_buf, os_paths.sys_class_net_driver_version_fmt, .{iface}) catch "";
        if (nic_driver_path.len > 0) {
            if (readTrimFile(allocator, nic_driver_path)) |drv_ver| {
                try items.append(allocator, .{
                    .category = "Network Interface",
                    .name = try std.fmt.allocPrint(allocator, "{s} Driver Version", .{iface}),
                    .value = drv_ver,
                    .status = .pass,
                    .recommendation = null,
                });
            }
        }

        // P2-10: NIC PCI 地址（设备 ID）
        const nic_pci_path = std.fmt.bufPrint(&if_path_buf, os_paths.sys_class_net_uevent_fmt, .{iface}) catch "";
        if (nic_pci_path.len > 0) {
            if (readTrimFile(allocator, nic_pci_path)) |uevent| {
                // 提取 PCI ID
                var pci_id: []const u8 = "N/A";
                if (std.mem.indexOf(u8, uevent, "PCI_ID=")) |id_idx| {
                    const line_end = std.mem.indexOfScalar(u8, uevent[id_idx..], '\n') orelse uevent[id_idx..].len;
                    pci_id = try allocator.dupe(u8, uevent[id_idx + 7 .. id_idx + line_end]);
                } else {
                    pci_id = try allocator.dupe(u8, uevent[0..@min(uevent.len, 48)]);
                }
                try items.append(allocator, .{
                    .category = "Network Interface",
                    .name = try std.fmt.allocPrint(allocator, "{s} PCI Device ID", .{iface}),
                    .value = pci_id,
                    .status = .pass,
                    .recommendation = null,
                });
            }
        }
    }

    // P2-10: GPU 硬件检测——扫描 /sys/class/drm/card*/device/uevent
    var gpu_idx: u8 = 0;
    while (gpu_idx < 8) : (gpu_idx += 1) {
        var drm_buf: [128]u8 = undefined;
        const drm_path = std.fmt.bufPrint(&drm_buf, os_paths.sys_class_drm_card_uevent_fmt, .{gpu_idx}) catch break;
        if (readTrimFile(allocator, drm_path)) |uevent| {
            // 提取 GPU 厂商信息
            var gpu_name: []const u8 = "GPU";
            var gpu_driver: []const u8 = "unknown";
            if (std.mem.indexOf(u8, uevent, "DRIVER=")) |d_idx| {
                const line_end = std.mem.indexOfScalar(u8, uevent[d_idx..], '\n') orelse uevent[d_idx..].len;
                gpu_driver = try allocator.dupe(u8, uevent[d_idx + 7 .. d_idx + line_end]);
            }
            if (std.mem.indexOf(u8, uevent, "PCI_ID=")) |p_idx| {
                const line_end = std.mem.indexOfScalar(u8, uevent[p_idx..], '\n') orelse uevent[p_idx..].len;
                gpu_name = try allocator.dupe(u8, uevent[p_idx + 7 .. p_idx + line_end]);
            }
            try items.append(allocator, .{
                .category = "GPU",
                .name = try std.fmt.allocPrint(allocator, "GPU card{d}", .{gpu_idx}),
                .value = try std.fmt.allocPrint(allocator, "{s} (driver: {s})", .{ gpu_name, gpu_driver }),
                .status = .pass,
                .recommendation = null,
            });
        }
    }

    // P2-10: NVIDIA GPU 检测（通过 nvidia-smi）
    {
        var threaded = std.Io.Threaded.init(allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        if (std.process.run(allocator, io, .{
            .argv = &.{ "nvidia-smi", "--query-gpu=name,memory.total,driver_version", "--format=csv,noheader" },
        }) catch null) |res| {
            defer allocator.free(res.stdout);
            defer allocator.free(res.stderr);
            if (res.term == .exited and res.term.exited == 0 and res.stdout.len > 0) {
                var line_it = std.mem.tokenizeAny(u8, res.stdout, "\n");
                while (line_it.next()) |line| {
                    try items.append(allocator, .{
                        .category = "GPU",
                        .name = "NVIDIA GPU",
                        .value = try allocator.dupe(u8, std.mem.trim(u8, line, " \t\r\n")),
                        .status = .pass,
                        .recommendation = null,
                    });
                }
            }
        }
    }

    // 7. BPF 文件系统状态
    if (readTrimFile(allocator, os_paths.proc_mounts)) |mounts| {
        const has_bpf = std.mem.indexOf(u8, mounts, "bpf /sys/fs/bpf") != null;
        try items.append(allocator, .{
            .category = "eBPF/XDP",
            .name = "bpf_fs Mount (/sys/fs/bpf)",
            .value = if (has_bpf) "Mounted" else "Not mounted",
            .status = if (has_bpf) .pass else .warn,
            .recommendation = if (!has_bpf) "Mount bpffs: 'mount -t bpf bpf /sys/fs/bpf' for pinning XDP redirect maps" else null,
        });
    }

    return items.toOwnedSlice(allocator);
}

/// 打印 ASCII 诊断体检报告与修复脚本建议
pub fn printDoctorReport(host_name: []const u8, items: []const CheckItem) void {
    std.debug.print("====================================================================================\n", .{});
    std.debug.print("zlbench doctor - environment and hardware checks: [{s}]\n", .{host_name});
    std.debug.print("====================================================================================\n", .{});
    std.debug.print("{s:<18} | {s:<28} | {s:<24} | {s:<6}\n", .{
        "Category",
        "Check Item",
        "Detected Value",
        "Status",
    });
    std.debug.print("------------------------------------------------------------------------------------\n", .{});

    var pass_count: usize = 0;
    var warn_count: usize = 0;
    var fail_count: usize = 0;

    for (items) |it| {
        switch (it.status) {
            .pass => pass_count += 1,
            .warn => warn_count += 1,
            .fail => fail_count += 1,
        }
        std.debug.print("{s:<18} | {s:<28} | {s:<24} | {s:<6}\n", .{
            it.category,
            it.name,
            it.value,
            it.status.toStr(),
        });
    }

    std.debug.print("------------------------------------------------------------------------------------\n", .{});
    std.debug.print("Doctor Verdict: {d} Passed | {d} Warnings | {d} Failures\n", .{
        pass_count,
        warn_count,
        fail_count,
    });
    std.debug.print("====================================================================================\n", .{});

    // 打印针对性修复建议
    var has_remediations = false;
    for (items) |it| {
        if (it.recommendation) |_| {
            if (!has_remediations) {
                std.debug.print("\n>>> Recommended Remediation Actions:\n", .{});
                has_remediations = true;
            }
            std.debug.print("  [*] [{s} - {s}]:\n      -> {s}\n", .{
                it.category,
                it.name,
                it.recommendation.?,
            });
        }
    }
    if (has_remediations) {
        std.debug.print("\n", .{});
    }
}

/// 输出 JSON 格式
pub fn printDoctorJson(allocator: std.mem.Allocator, host_name: []const u8, items: []const CheckItem) !void {
    _ = allocator;
    metrics.printStdout("{{\n  \"host\": \"{s}\",\n  \"checks\": [\n", .{host_name});
    for (items, 0..) |it, idx| {
        metrics.printStdout("    {{\n", .{});
        metrics.printStdout("      \"category\": \"{s}\",\n", .{it.category});
        metrics.printStdout("      \"name\": \"{s}\",\n", .{it.name});
        metrics.printStdout("      \"value\": \"{s}\",\n", .{it.value});
        metrics.printStdout("      \"status\": \"{s}\"", .{it.status.toStr()});
        if (it.recommendation) |r| {
            metrics.printStdout(",\n      \"recommendation\": \"{s}\"\n", .{r});
        } else {
            metrics.printStdout("\n", .{});
        }
        metrics.printStdout("    }}{s}\n", .{if (idx + 1 < items.len) "," else ""});
    }
    metrics.printStdout("  ]\n}}\n", .{});
}

/// 总入口：支持本地诊断与分布式全集群跨节点健康诊断
pub fn runDoctor(
    allocator: std.mem.Allocator,
    zl_cfg: ZlbenchConfig,
    opt_iface: ?[]const u8,
    json_output: bool,
    distributed: bool,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    const iface_cfg = opt_iface orelse zl_cfg.target.iface;
    const iface: ?[]const u8 = if (iface_cfg.len > 0) iface_cfg else null;

    if (!distributed) {
        const local_items = try runLocalDoctor(arena_alloc, iface);
        if (json_output) {
            try printDoctorJson(arena_alloc, "localhost", local_items);
        } else {
            printDoctorReport("localhost (Controller)", local_items);
        }
        return;
    }

    // 分布式集群诊断：遍历所有发压机与 SUT 进行环境体检
    std.debug.print(">>> Initiating Cluster-Wide Distributed Environment Doctor Diagnostic <<<\n\n", .{});

    // 1. 本机控制机
    const local_items = try runLocalDoctor(arena_alloc, iface);
    printDoctorReport("Controller (Local)", local_items);

    // 2. 远端集群节点
    const hosts = if (zl_cfg.cluster.generators.len > 0) blk: {
        var h_list: std.ArrayListUnmanaged([]const u8) = .empty;
        for (zl_cfg.cluster.generators) |g| {
            if (g.ip.len > 0) try h_list.append(arena_alloc, g.ip);
        }
        break :blk try h_list.toOwnedSlice(arena_alloc);
    } else zl_cfg.cluster.hosts;

    for (hosts) |host| {
        var cmd_buf: [256]u8 = undefined;
        const remote_cmd = std.fmt.bufPrint(&cmd_buf, "{s} doctor --json", .{zl_cfg.cluster.remote_bin}) catch continue;
        const res = cluster.execSsh(allocator, zl_cfg.cluster.bind_ip, host, remote_cmd, .{ .host_key_policy = zl_cfg.cluster.host_key_policy }) catch |err| {
            std.debug.print("  [✗] Failed to run doctor on remote host {s}: {}\n\n", .{ host, err });
            continue;
        };
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);

        if (res.term.exited != 0) {
            std.debug.print("  [✗] Remote doctor on {s} failed (term: {any})\n\n", .{ host, res.term });
            continue;
        }

        const raw_output = if (std.mem.indexOfScalar(u8, res.stdout, '{') != null) res.stdout else res.stderr;
        const json_start = std.mem.indexOfScalar(u8, raw_output, '{') orelse continue;
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_output[json_start..], .{}) catch continue;
        defer parsed.deinit();

        const root = parsed.value;
        if (root != .object) continue;
        const checks = root.object.get("checks") orelse continue;
        if (checks != .array) continue;

        var r_items: std.ArrayListUnmanaged(CheckItem) = .empty;
        defer r_items.deinit(allocator);

        for (checks.array.items) |c_val| {
            if (c_val != .object) continue;
            const cat = if (c_val.object.get("category")) |v| if (v == .string) v.string else "" else "";
            const nm = if (c_val.object.get("name")) |v| if (v == .string) v.string else "" else "";
            const val = if (c_val.object.get("value")) |v| if (v == .string) v.string else "" else "";
            const st_str = if (c_val.object.get("status")) |v| if (v == .string) v.string else "" else "";
            const rec = if (c_val.object.get("recommendation")) |v| if (v == .string) v.string else null else null;

            var st: CheckStatus = .pass;
            if (std.mem.eql(u8, st_str, "WARN")) st = .warn;
            if (std.mem.eql(u8, st_str, "FAIL")) st = .fail;

            try r_items.append(allocator, .{
                .category = cat,
                .name = nm,
                .value = val,
                .status = st,
                .recommendation = rec,
            });
        }

        var host_label_buf: [64]u8 = undefined;
        const host_label = std.fmt.bufPrint(&host_label_buf, "Generator Node [{s}]", .{host}) catch host;
        printDoctorReport(host_label, r_items.items);
    }
}
