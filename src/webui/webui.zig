//! WebUI 服务：HTTP 监听、连接接受与生命周期。
const std = @import("std");
pub const config_mod = @import("../config/config.zig");
pub const time = @import("../stats/time.zig");
pub const security = @import("../security/guard.zig");
const signals = @import("../signals.zig");

const c = @cImport({
    @cInclude("sys/types.h");
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("arpa/inet.h");
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("stdlib.h");
    @cInclude("sys/time.h");
});

/// 基于 Linux futex 的 Mutex：锁竞争时线程睡眠而非自旋，高并发 API 请求下避免 CPU 空转浪费。
/// 比纯自旋锁在大规模并发下节能且吞吐稳定；临界区很短时首次仍走快速 cmpxchg 无争用路径。
pub const http_util = @import("http_util.zig");
pub const jobs = @import("jobs.zig");
pub const routes = @import("routes.zig");
const routes_dispatch = @import("routes_dispatch.zig");
const DEFAULT_MAX_CONCURRENT = http_util.DEFAULT_MAX_CONCURRENT;
const handleClientThread = routes_dispatch.handleClientThread;
const jobStorePath = jobs.jobStorePath;
const loadApiToken = http_util.loadApiToken;
const restoreJobHistory = jobs.restoreJobHistory;
pub fn startServer(allocator: std.mem.Allocator, host: []const u8, port: u16, zl_cfg: config_mod.ZlbenchConfig) !void {
    http_util.g_api_token = loadApiToken();
    http_util.g_bind_host = host;
    if (!security.isLoopbackBind(host) and http_util.g_api_token.len == 0) {
        if (!security.insecureBindOverride()) {
            std.debug.print(
                "Security:           [FATAL] 控制面绑定 {s}（非回环）但 ZLBENCH_API_TOKEN 未设置，拒绝启动。\n" ++
                    "                    修复：export ZLBENCH_API_TOKEN=<token>，或只绑回环（--host 127.0.0.1）。\n" ++
                    "                    显式承担风险继续：export ZLBENCH_INSECURE_UNAUTH_BIND=1（仍不建议）。\n",
                .{if (host.len == 0) "::" else host},
            );
            std.process.exit(2);
        }
    }
    // 评审 P2-9：重启不丢任务历史（面板与 CI 都能回看上一次判定）
    const restored_jobs = restoreJobHistory(allocator);
    if (restored_jobs > 0) {
        std.debug.print("Job History:        [OK] 已从 {s} 恢复 {d} 条任务记录\n", .{ jobStorePath(), restored_jobs });
    }

    // 初始化 WebUI 静态资源目录（环境变量 ZLBENCH_WEBUI_DIR 可覆盖默认路径）
    if (c.getenv("ZLBENCH_WEBUI_DIR")) |env_dir| {
        const dir = std.mem.span(env_dir);
        if (dir.len > 0) http_util.g_webui_dir = dir;
    }
    const sock_fd = c.socket(c.AF_INET6, c.SOCK_STREAM, 0);
    if (sock_fd < 0) return error.SocketCreationFailed;
    defer _ = c.close(sock_fd);

    const optval: c_int = 1;
    _ = c.setsockopt(sock_fd, c.SOL_SOCKET, c.SO_REUSEADDR, &optval, @sizeOf(c_int));
    _ = c.setsockopt(sock_fd, c.SOL_SOCKET, c.SO_REUSEPORT, &optval, @sizeOf(c_int));
    // 双栈监听：关闭 V6ONLY，使 IPv4 客户端经 ::ffff:x.x.x.x 也能连入。
    // 失败即意味着 IPv4 静默不可达，必须显式告警而不是忽略返回值。
    var v6only: c_int = 0;
    if (c.setsockopt(sock_fd, c.IPPROTO_IPV6, c.IPV6_V6ONLY, &v6only, @sizeOf(c_int)) != 0) {
        std.debug.print("WARN: 关闭 IPV6_V6ONLY 失败，IPv4 客户端可能不可达（检查 net.ipv6.bindv6only）\n", .{});
    }

    // 双栈绑定地址：IPv6 字面量直用；IPv4 字面量转 ::ffff:a.b.c.d；
    // 0.0.0.0 / 空 / 主机名 → ::（同时收 IPv4/IPv6）。
    var addr: c.sockaddr_in6 = std.mem.zeroes(c.sockaddr_in6);
    addr.sin6_family = c.AF_INET6;
    addr.sin6_port = std.mem.nativeToBig(u16, port);

    var host_buf: [64]u8 = undefined;
    const host_z = try std.fmt.bufPrintZ(&host_buf, "{s}", .{host});
    var v4: c.in_addr = undefined;
    if (c.inet_pton(c.AF_INET6, host_z.ptr, &addr.sin6_addr) == 1) {
        // IPv6 字面量（含未指明 ::）已写入 addr.sin6_addr
    } else if (c.inet_pton(c.AF_INET, host_z.ptr, &v4) == 1 and v4.s_addr != 0) {
        // IPv4 → ::ffff:a.b.c.d 双栈映射地址
        addr.sin6_addr = std.mem.zeroes(c.in6_addr);
        var mapped_buf: [80]u8 = undefined;
        const mapped_z = std.fmt.bufPrintZ(&mapped_buf, "::ffff:{s}", .{host}) catch null;
        if (mapped_z) |mz| {
            _ = c.inet_pton(c.AF_INET6, mz.ptr, &addr.sin6_addr);
        }
    } else {
        // 0.0.0.0 / 主机名 / 空 → :: （双栈 any）
        addr.sin6_addr = std.mem.zeroes(c.in6_addr);
    }

    if (c.bind(sock_fd, @ptrCast(&addr), @sizeOf(c.sockaddr_in6)) < 0) {
        return error.BindFailed;
    }

    if (c.listen(sock_fd, 128) < 0) {
        return error.ListenFailed;
    }

    std.debug.print("===================================================================\n", .{});
    std.debug.print("zlbench ui - web console and REST API\n", .{});
    std.debug.print("===================================================================\n", .{});
    // 横幅必须显示真实绑定地址：绑全部接口时打印 [::] 并显式告警，
    // 不得把 0.0.0.0 显示成 127.0.0.1（会掩盖控制面对网络的暴露面）。
    var banner_buf: [80]u8 = undefined;
    const bind_all = security.isWildcardBind(host);
    const banner_host = blk: {
        if (bind_all) break :blk "[::]";
        if (std.mem.indexOfScalar(u8, host, ':') != null) {
            break :blk std.fmt.bufPrint(&banner_buf, "[{s}]", .{host}) catch host; // IPv6 加方括号
        }
        break :blk host;
    };
    std.debug.print("WebUI Dashboard:    http://{s}:{d}/\n", .{ banner_host, port });
    std.debug.print("CI/CD REST API:     POST http://{s}:{d}/api/v1/benchmark (Blocking CI)\n", .{ banner_host, port });
    std.debug.print("Job Queue API:      POST http://{s}:{d}/api/v1/jobs, GET /api/v1/jobs\n", .{ banner_host, port });
    std.debug.print("Static Assets:      {s}/ (hot-reload, no recompile needed)\n", .{http_util.g_webui_dir});
    std.debug.print("Status:             Online & Listening for CI/CD invocations\n", .{});
    http_util.g_conn_gate.max = blk: {
        const env = c.getenv("ZLBENCH_MAX_CONCURRENT");
        if (env) |e| {
            const s = std.mem.span(e);
            if (std.fmt.parseInt(u32, s, 10)) |n| break :blk n else |_| {}
        }
        break :blk DEFAULT_MAX_CONCURRENT;
    };
    if (http_util.g_api_token.len == 0) {
        const sec_msg = if (security.insecureBindOverride() and !security.isLoopbackBind(host))
            "[WARN] ZLBENCH_INSECURE_UNAUTH_BIND=1 已显式放行未鉴权非回环绑定 —— REST API 处于未鉴权开放状态，仅限可信内网使用"
        else
            "ZLBENCH_API_TOKEN 未设置 —— /api/* 无鉴权，请确认仅回环/可信网络可达";
        std.debug.print("Security:           {s}\n", .{sec_msg});
    } else {
        std.debug.print("Security:           Bearer token auth ENABLED (/api/* requires Authorization header)\n", .{});
    }
    const allowlist = security.envAllowlist();
    if (allowlist.len == 0) {
        std.debug.print("Security:           target allowlist: OFF (set ZLBENCH_TARGET_ALLOWLIST to restrict benchmark targets)\n", .{});
    } else {
        std.debug.print("Security:           target allowlist: {s}\n", .{allowlist});
    }
    if (bind_all) {
        std.debug.print("Security:           [WARNING] 控制面监听全部接口 (0.0.0.0/::)，网络内可达；" ++
            "仅本机使用请加 --host 127.0.0.1，跨机使用务必配置令牌与防火墙\n", .{});
    }
    std.debug.print("===================================================================\n", .{});

    http_util.g_zl_cfg = &zl_cfg;
    defer {
        jobs.global_ui_state.stop_requested.store(true, .release);
        while (true) {
            jobs.global_ui_state.lock.lock();
            const running = jobs.global_ui_state.running;
            jobs.global_ui_state.lock.unlock();
            if (!running and http_util.g_conn_gate.active.load(.acquire) == 0) break;
            time.sleepNs(10_000_000);
        }
        http_util.g_zl_cfg = null;
        jobs.global_ui_state.live_endpoints.deinit(std.heap.page_allocator);
        jobs.global_ui_state.live_endpoints = .empty;
        for (&jobs.global_ui_state.jobs) |*job| {
            if (job.endpoint_json) |detail| std.heap.page_allocator.free(detail);
            job.endpoint_json = null;
        }
    }
    var client_addr: c.sockaddr_storage = std.mem.zeroes(c.sockaddr_storage);
    var client_len: c.socklen_t = @sizeOf(c.sockaddr_storage);

    while (true) {
        if (signals.requested()) {
            std.debug.print("WebUI: 收到终止信号，关闭监听并退出\n", .{});
            break;
        }
        const client_fd = c.accept(sock_fd, @ptrCast(&client_addr), &client_len);
        if (client_fd < 0) {
            time.sleepNs(10_000_000);
            continue;
        }
        // 读/写超时保护：防止 hung/静默客户端长时间占用单线程 accept 循环。
        const rcv_tv = c.timeval{ .tv_sec = 10, .tv_usec = 0 };
        _ = c.setsockopt(client_fd, c.SOL_SOCKET, c.SO_RCVTIMEO, &rcv_tv, @sizeOf(c.timeval));
        // 发送超时：不读响应的客户端不得让 send（大块 JSON / 35KB 静态页）无限阻塞。
        const snd_tv = c.timeval{ .tv_sec = 10, .tv_usec = 0 };
        _ = c.setsockopt(client_fd, c.SOL_SOCKET, c.SO_SNDTIMEO, &snd_tv, @sizeOf(c.timeval));

        // P1-4: 非阻塞处理——每个客户端连接独立线程处理，accept 循环不被阻塞
        // P3-16: 并发请求限制——防止恶意/误操作耗尽 fd/线程资源
        const acquired = http_util.g_conn_gate.active.fetchAdd(1, .acq_rel);
        if (acquired >= http_util.g_conn_gate.max) {
            _ = http_util.g_conn_gate.active.fetchSub(1, .release);
            const msg = "HTTP/1.1 429 Too Many Requests\r\nContent-Length: 16\r\nConnection: close\r\n\r\n429 Rate Limited\n";
            _ = c.send(client_fd, msg.ptr, msg.len, 0);
            _ = c.close(client_fd);
            continue;
        }

        const thread = std.Thread.spawn(.{}, handleClientThread, .{ allocator, client_fd }) catch {
            _ = http_util.g_conn_gate.active.fetchSub(1, .release);
            _ = c.close(client_fd);
            continue;
        };
        thread.detach();
    }
}
