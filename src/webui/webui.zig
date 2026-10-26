const std = @import("std");
pub const static = @import("static.zig");
pub const cli = @import("../cli.zig");
pub const config_mod = @import("../config/config.zig");
pub const runner = @import("../scenarios/runner.zig");
pub const cluster = @import("../orchestrator/cluster.zig");
pub const adaptive = @import("../scenarios/adaptive.zig");
pub const report_mod = @import("../report/report.zig");
pub const metrics_mod = @import("../stats/metrics.zig");
pub const time = @import("../stats/time.zig");
pub const security = @import("../security/guard.zig");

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
pub const FutexMutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    // 0 = unlocked, 1 = locked (fast path, no waiters), 2 = locked + contended (has waiters)

    const SPIN_HINT: u32 = 32;

    pub fn lock(self: *FutexMutex) void {
        // 快速路径：无争用直接拿锁
        if (self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) return;

        // 慢路径：有争用，先短自旋（避免一次 futex syscall 的开销），再退化为 futex wait
        var spins: u32 = 0;
        var s = self.state.load(.monotonic);
        while (true) {
            if (s == 0) {
                if (self.state.cmpxchgStrong(0, 2, .acquire, .monotonic) == null) return;
                s = self.state.load(.monotonic);
                continue;
            }
            if (spins < SPIN_HINT) {
                spins += 1;
                std.atomic.spinLoopHint();
                s = self.state.load(.monotonic);
                continue;
            }
            // 标记为 contended（若尚未标记），然后 futex wait
            if (s != 2) {
                if (self.state.cmpxchgStrong(s, 2, .monotonic, .monotonic) == null) s = 2 else {
                    s = self.state.load(.monotonic);
                    continue;
                }
            }
            _ = std.os.linux.futex(
                @ptrCast(&self.state.raw),
                .{ .cmd = .WAIT, .private = true },
                2,
                .{ .timeout = null },
                null,
                0,
            );
            s = self.state.load(.monotonic);
        }
    }

    pub fn unlock(self: *FutexMutex) void {
        const prev = self.state.swap(0, .release);
        if (prev == 2) {
            // 有等待者，唤醒一个
            _ = std.os.linux.futex(
                @ptrCast(&self.state.raw),
                .{ .cmd = .WAKE, .private = true },
                1,
                .{ .timeout = null },
                null,
                0,
            );
        }
    }
};

pub const JobStatus = enum {
    QUEUED,
    RUNNING,
    COMPLETED,
    FAILED,

    pub fn asString(self: JobStatus) []const u8 {
        return switch (self) {
            .QUEUED => "QUEUED",
            .RUNNING => "RUNNING",
            .COMPLETED => "COMPLETED",
            .FAILED => "FAILED",
        };
    }
};

pub const BenchmarkJob = struct {
    job_id_buf: [32]u8 = [_]u8{0} ** 32,
    job_id_len: usize = 0,
    project_buf: [64]u8 = [_]u8{0} ** 64,
    project_len: usize = 0,
    target_url_buf: [256]u8 = [_]u8{0} ** 256,
    target_url_len: usize = 0,
    scenario_buf: [32]u8 = [_]u8{0} ** 32,
    scenario_len: usize = 0,
    protocol_buf: [16]u8 = [_]u8{0} ** 16,
    protocol_len: usize = 0,
    concurrency: usize = 1000,
    duration_s: f64 = 10.0,
    max_p99_ms: f64 = 25.0,
    min_qps: f64 = 100.0,
    max_error_rate: f64 = 0.5,
    status: JobStatus = .QUEUED,
    sla_pass: bool = false,
    qps: f64 = 0.0,
    mb_s: f64 = 0.0,
    p50_ms: f64 = 0.0,
    p90_ms: f64 = 0.0,
    p99_ms: f64 = 0.0,
    errors: u64 = 0,
    error_rate_pct: f64 = 0.0,
    knee_conns: usize = 0,
    safe_conns: usize = 0,
    total_requests: u64 = 0,
    elapsed_s: f64 = 0.0,
    created_at_s: i64 = 0,
    last_agg: ?metrics_mod.AggregatedMetrics = null,

    pub fn id(self: *const BenchmarkJob) []const u8 {
        return self.job_id_buf[0..self.job_id_len];
    }
    pub fn project(self: *const BenchmarkJob) []const u8 {
        return if (self.project_len > 0) self.project_buf[0..self.project_len] else "default-project";
    }
    pub fn targetUrl(self: *const BenchmarkJob) []const u8 {
        return self.target_url_buf[0..self.target_url_len];
    }
    pub fn scenario(self: *const BenchmarkJob) []const u8 {
        return if (self.scenario_len > 0) self.scenario_buf[0..self.scenario_len] else "blast";
    }
};

pub const MAX_JOBS = 32;

pub const WebUiState = struct {
    lock: FutexMutex = .{},
    running: bool = false,
    stop_requested: bool = false,
    current_job_id_buf: [32]u8 = [_]u8{0} ** 32,
    current_job_id_len: usize = 0,

    jobs: [MAX_JOBS]BenchmarkJob = [_]BenchmarkJob{.{}} ** MAX_JOBS,
    job_count: usize = 0,
    next_id: usize = 1001,
};

pub var global_ui_state = WebUiState{};

/// 并发请求计数器：限制同时处理的客户端连接数，防止恶意/误操作耗尽 fd/线程资源。
/// 上限可通过环境变量 ZLBENCH_MAX_CONCURRENT 覆盖（默认 64）。
const DEFAULT_MAX_CONCURRENT: u32 = 64;
var g_concurrent_requests = std.atomic.Value(u32).init(0);
var g_max_concurrent: u32 = DEFAULT_MAX_CONCURRENT;

/// JSON 字符串转义：将双引号、反斜杠、控制字符转义为 JSON 安全序列。
/// 防止用户输入（project/target_url 等）破坏 JSON 结构或注入恶意 JSON。
fn escapeJsonString(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0...8, 11...12, 14...31 => {
                var hex_buf: [8]u8 = undefined;
                const hex = std.fmt.bufPrint(&hex_buf, "\\u{x:0>4}", .{ch}) catch "\\u0000";
                try out.appendSlice(allocator, hex);
            },
            else => try out.append(allocator, ch),
        }
    }
    return out.toOwnedSlice(allocator);
}

/// 全局 ZlbenchConfig 引用：WebUI 启动时从 main.zig 传入，用于获取集群节点列表。
/// 生命周期与进程一致，不需要释放。
var g_zl_cfg: ?*const config_mod.ZlbenchConfig = null;

/// CI/CD API 鉴权令牌（来自环境变量 ZLBENCH_API_TOKEN）。
/// 为空表示未启用鉴权 —— 启动时会显著告警，REST API 完全开放，仅限可信内网/本地开发。
var g_api_token: []const u8 = "";

fn loadApiToken() []const u8 {
    // libc getenv：进程环境字符串，生命周期与进程一致，无需复制
    const raw = c.getenv("ZLBENCH_API_TOKEN") orelse return "";
    return std.mem.span(raw);
}

/// WebUI 静态资源目录路径（环境变量 ZLBENCH_WEBUI_DIR 可覆盖）。
/// 优先从该目录读取 index.html 及其他静态文件；
/// 读取失败时回退到编译时嵌入版本（static.INDEX_HTML）。
/// 这样修改前端页面后无需重新编译，直接替换文件即可生效。
const DEFAULT_WEBUI_DIR = "src/webui/assets";

var g_webui_dir: []const u8 = DEFAULT_WEBUI_DIR;

/// 尝试从文件系统读取 WebUI 页面 HTML。
/// 查找顺序：
///   1. 环境变量 ZLBENCH_WEBUI_DIR 指定的目录下的 index.html
///   2. 默认目录 src/webui/assets/index.html
///   3. 回退到编译时嵌入的 static.INDEX_HTML
fn loadHtmlFromAssets(allocator: std.mem.Allocator) []const u8 {
    // 首次调用时从环境变量加载自定义目录
    if (std.mem.eql(u8, g_webui_dir, DEFAULT_WEBUI_DIR)) {
        if (c.getenv("ZLBENCH_WEBUI_DIR")) |env_dir| {
            const dir = std.mem.span(env_dir);
            if (dir.len > 0) g_webui_dir = dir;
        }
    }

    // 尝试读取 <g_webui_dir>/index.html
    // Zig 0.16 文件 IO 需要显式 std.Io 实例
    const io = std.Io.Threaded.global_single_threaded.io();
    var path_buf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/index.html", .{g_webui_dir}) catch return static.INDEX_HTML;
    const buf = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(2_000_000)) catch return static.INDEX_HTML;
    if (buf.len == 0) {
        allocator.free(buf);
        return static.INDEX_HTML;
    }
    return buf;
}

/// 尝试从文件系统读取静态资源文件（CSS/JS/图片等）。
/// 路径映射：/assets/style.css → <g_webui_dir>/style.css
/// 返回文件内容，找不到时返回 null。
fn loadStaticAsset(allocator: std.mem.Allocator, url_path: []const u8) ?[]const u8 {
    // 安全检查：防止路径穿越攻击
    if (std.mem.indexOf(u8, url_path, "..") != null) return null;

    // 去掉 /assets/ 前缀
    const prefix = "/assets/";
    if (!std.mem.startsWith(u8, url_path, prefix)) return null;
    const rel_path = url_path[prefix.len..];
    if (rel_path.len == 0) return null;

    // Zig 0.16 文件 IO 需要显式 std.Io 实例
    const io = std.Io.Threaded.global_single_threaded.io();
    var path_buf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ g_webui_dir, rel_path }) catch return null;
    const buf = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(2_000_000)) catch return null;
    if (buf.len == 0) {
        allocator.free(buf);
        return null;
    }
    return buf;
}

/// 根据文件扩展名返回 Content-Type
fn contentTypeForPath(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".html") or std.mem.endsWith(u8, path, ".htm")) return "text/html; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".css")) return "text/css; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".js")) return "application/javascript; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".json")) return "application/json; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".svg")) return "image/svg+xml";
    if (std.mem.endsWith(u8, path, ".png")) return "image/png";
    if (std.mem.endsWith(u8, path, ".jpg") or std.mem.endsWith(u8, path, ".jpeg")) return "image/jpeg";
    if (std.mem.endsWith(u8, path, ".ico")) return "image/x-icon";
    return "application/octet-stream";
}

/// 从 HTTP 请求中提取指定头部值（大小写不敏感）
fn httpHeader(req: []const u8, name: []const u8) ?[]const u8 {
    const header_end = std.mem.indexOf(u8, req, "\r\n\r\n") orelse req.len;
    var it = std.mem.splitScalar(u8, req[0..header_end], '\n');
    _ = it.next(); // 跳过 request line
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, "\r");
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " ");
        const val = std.mem.trim(u8, line[colon + 1 ..], " ");
        if (std.ascii.eqlIgnoreCase(key, name)) return val;
    }
    return null;
}

/// 鉴权判定：未配置 token 时放行（启动已告警）；配置后要求
/// Authorization: Bearer <token> 或 X-API-Token: <token> 精确匹配
fn authorized(req: []const u8) bool {
    if (g_api_token.len == 0) return true;
    const raw = httpHeader(req, "authorization") orelse httpHeader(req, "x-api-token") orelse return false;
    var tok = raw;
    if (std.ascii.startsWithIgnoreCase(raw, "Bearer ")) tok = raw[7..];
    return security.tokenEquals(g_api_token, std.mem.trim(u8, tok, " "));
}

pub fn startServer(allocator: std.mem.Allocator, host: []const u8, port: u16, zl_cfg: config_mod.ZlbenchConfig) !void {
    g_zl_cfg = &zl_cfg;
    g_api_token = loadApiToken();
    // b5f: 绑定到非回环地址却没有令牌 = 把压测执行器裸露给整个网络。
    // 这类"方便调试"的默认值在真实事故里代价最高，直接在启动期 fail-closed。
    if (!security.isLoopbackBind(host) and g_api_token.len == 0) {
        std.debug.print(
            "Security:           [FATAL] 控制面绑定 {s} 但 ZLBENCH_API_TOKEN 未设置 —— 拒绝启动。\n" ++
                "                    仅本机使用：加 --host 127.0.0.1；跨机使用：先 export ZLBENCH_API_TOKEN=<token>\n",
            .{if (host.len == 0) "::" else host},
        );
        return error.MissingApiToken;
    }
    // 初始化 WebUI 静态资源目录（环境变量 ZLBENCH_WEBUI_DIR 可覆盖默认路径）
    if (c.getenv("ZLBENCH_WEBUI_DIR")) |env_dir| {
        const dir = std.mem.span(env_dir);
        if (dir.len > 0) g_webui_dir = dir;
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
    std.debug.print("🌐 ZLBench Enterprise WebUI & CI/CD Automation Gateway\n", .{});
    std.debug.print("===================================================================\n", .{});
    // 横幅必须显示真实绑定地址：绑全部接口时打印 [::] 并显式告警，
    // 不得把 0.0.0.0 显示成 127.0.0.1（会掩盖控制面对网络的暴露面）。
    var banner_buf: [80]u8 = undefined;
    const bind_all = std.mem.eql(u8, host, "0.0.0.0") or std.mem.eql(u8, host, "::") or host.len == 0;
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
    std.debug.print("Static Assets:      {s}/ (hot-reload, no recompile needed)\n", .{g_webui_dir});
    std.debug.print("Status:             Online & Listening for CI/CD invocations\n", .{});
    g_max_concurrent = blk: {
        const env = c.getenv("ZLBENCH_MAX_CONCURRENT");
        if (env) |e| {
            const s = std.mem.span(e);
            if (std.fmt.parseInt(u32, s, 10)) |n| break :blk n else |_| {}
        }
        break :blk DEFAULT_MAX_CONCURRENT;
    };
    if (g_api_token.len == 0) {
        std.debug.print("Security:           ZLBENCH_API_TOKEN 未设置 —— 仅回环可达，POST /api/* 无鉴权\n", .{});
    } else {
        std.debug.print("Security:           Bearer token auth ENABLED (POST /api/* requires Authorization header)\n", .{});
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

    var client_addr: c.sockaddr_storage = std.mem.zeroes(c.sockaddr_storage);
    var client_len: c.socklen_t = @sizeOf(c.sockaddr_storage);

    while (true) {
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
        const acquired = g_concurrent_requests.fetchAdd(1, .acq_rel);
        if (acquired >= g_max_concurrent) {
            _ = g_concurrent_requests.fetchSub(1, .release);
            const msg = "HTTP/1.1 429 Too Many Requests\r\nContent-Length: 16\r\nConnection: close\r\n\r\n429 Rate Limited\n";
            _ = c.send(client_fd, msg.ptr, msg.len, 0);
            _ = c.close(client_fd);
            continue;
        }

        _ = std.Thread.spawn(.{}, handleClientThread, .{ allocator, client_fd }) catch {
            _ = g_concurrent_requests.fetchSub(1, .release);
            _ = c.close(client_fd);
            continue;
        };
    }
}

/// 线程入口：处理完客户端后递减并发计数器
fn handleClientThread(allocator: std.mem.Allocator, fd: c_int) void {
    defer _ = g_concurrent_requests.fetchSub(1, .release);
    // fd 所有权默认在本线程；阻塞式 CI 路径会把 fd 交给更深层工作线程，
    // 此时 handleClient 会把 fd_owned 置 false —— 否则这里一关，工作线程只能写出空响应。
    var fd_owned = true;
    defer {
        if (fd_owned) _ = c.close(fd);
    }
    handleClient(allocator, fd, &fd_owned) catch |err| {
        std.debug.print("WebUI API error: {any}\n", .{err});
    };
}

fn handleClient(allocator: std.mem.Allocator, fd: c_int, fd_owned: *bool) !void {
    var req_buf: [8192]u8 = undefined;
    const n = c.recv(fd, &req_buf, req_buf.len - 1, 0);
    if (n <= 0) return;
    req_buf[@intCast(n)] = 0;
    const req = req_buf[0..@intCast(n)];

    var first_line_end: usize = 0;
    while (first_line_end < req.len and req[first_line_end] != '\r' and req[first_line_end] != '\n') : (first_line_end += 1) {}
    const first_line = req[0..first_line_end];

    var it = std.mem.splitScalar(u8, first_line, ' ');
    const method = it.next() orelse return;
    const raw_path = it.next() orelse return;

    // 路由分发
    if (std.mem.eql(u8, method, "GET") or std.mem.eql(u8, method, "HEAD")) {
        const is_head = std.mem.eql(u8, method, "HEAD");
        if (std.mem.eql(u8, raw_path, "/") or std.mem.eql(u8, raw_path, "/index.html")) {
            // 优先从文件系统读取 HTML（支持热更新），失败时回退到嵌入版本
            const html = loadHtmlFromAssets(allocator);
            defer if (html.ptr != static.INDEX_HTML.ptr) allocator.free(html);
            try sendHtmlResponse(fd, html, is_head);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/assets/")) {
            // 静态资源文件服务（CSS/JS/图片等），支持热更新
            if (loadStaticAsset(allocator, raw_path)) |asset| {
                defer allocator.free(asset);
                try sendStaticFileResponse(fd, asset, contentTypeForPath(raw_path), is_head);
            } else {
                try sendNotFound(fd);
            }
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/status")) {
            try sendStatusJson(allocator, fd);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/cluster/nodes") or std.mem.eql(u8, raw_path, "/api/cluster")) {
            try sendClusterNodesJson(allocator, fd);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/v1/jobs") or std.mem.eql(u8, raw_path, "/api/jobs")) {
            // 序列化失败（如 OOM）必须回显式 500，禁止静默回 0 字节。
            sendJobListJson(allocator, fd) catch |err| {
                std.debug.print("WebUI job list error: {any}\n", .{err});
                sendJsonResponse(fd, 500, "{\"status\":\"error\",\"message\":\"job list serialization failed\"}") catch {};
                return;
            };
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/v1/jobs/") or std.mem.startsWith(u8, raw_path, "/api/jobs/")) {
            try handleJobDetailRoute(allocator, fd, raw_path);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/export") or std.mem.eql(u8, raw_path, "/metrics")) {
            try sendExportResponse(allocator, fd, raw_path);
            return;
        } else if (std.mem.eql(u8, raw_path, "/ws/realtime")) {
            // P2-12: WebSocket 实时推送端点
            try handleWsRealtime(allocator, fd, req);
            return;
        }
    } else if (std.mem.eql(u8, method, "POST")) {
        // 所有写操作端点统一鉴权
        if (!authorized(req)) {
            try sendJsonResponse(fd, 401, "{\"status\":\"error\",\"message\":\"unauthorized\"}");
            return;
        }
        if (std.mem.startsWith(u8, raw_path, "/api/v1/benchmark") or std.mem.startsWith(u8, raw_path, "/api/benchmark")) {
            // CI/CD 核心：阻塞式同步测试出口 (SLA PASS=200, FAIL=412)
            // 引擎在压测时长内保持运行 —— 必须移出 accept 线程，否则会阻塞所有其它请求。
            const req_clone = try allocator.dupe(u8, req);
            errdefer allocator.free(req_clone);
            _ = std.Thread.spawn(.{}, runBlockingBenchmarkThread, .{ allocator, fd, req_clone }) catch {
                allocator.free(req_clone);
                try sendJsonResponse(fd, 500, "{\"status\":\"error\",\"message\":\"failed to spawn worker\"}");
                return;
            };
            fd_owned.* = false; // fd 所有权移交给工作线程
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/v1/jobs") or std.mem.startsWith(u8, raw_path, "/api/jobs")) {
            // CI/CD 核心：异步 Job 提交出口
            try handleAsyncJobSubmit(allocator, fd, req);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/start")) {
            try handleAsyncJobSubmit(allocator, fd, req);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/stop")) {
            global_ui_state.lock.lock();
            global_ui_state.stop_requested = true;
            global_ui_state.lock.unlock();
            try sendJsonResponse(fd, 200, "{\"status\":\"ok\",\"message\":\"Stop requested\"}");
            return;
        }
    }

    try sendNotFound(fd);
}

fn sendHtmlResponse(fd: c_int, content: []const u8, is_head: bool) !void {
    var header_buf: [256]u8 = undefined;
    const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{content.len});
    _ = c.send(fd, header.ptr, header.len, 0);
    if (!is_head) {
        _ = c.send(fd, content.ptr, content.len, 0);
    }
}

/// 发送静态文件响应（支持任意 Content-Type，用于 CSS/JS/图片等）
fn sendStaticFileResponse(fd: c_int, content: []const u8, content_type: []const u8, is_head: bool) !void {
    var header_buf: [256]u8 = undefined;
    const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\nCache-Control: no-cache\r\n\r\n", .{ content_type, content.len });
    _ = c.send(fd, header.ptr, header.len, 0);
    if (!is_head) {
        _ = c.send(fd, content.ptr, content.len, 0);
    }
}

fn sendJsonResponse(fd: c_int, status_code: u16, json_content: []const u8) !void {
    var header_buf: [256]u8 = undefined;
    const status_text = if (status_code == 200)
        "OK"
    else if (status_code == 201)
        "Created"
    else if (status_code == 412)
        "Precondition Failed"
    else if (status_code == 404)
        "Not Found"
    else
        "Bad Request";
    const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 {d} {s}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status_code, status_text, json_content.len });
    _ = c.send(fd, header.ptr, header.len, 0);
    _ = c.send(fd, json_content.ptr, json_content.len, 0);
}

fn sendNotFound(fd: c_int) !void {
    const not_found = "HTTP/1.1 404 Not Found\r\nContent-Length: 13\r\nConnection: close\r\n\r\n404 Not Found";
    _ = c.send(fd, not_found.ptr, not_found.len, 0);
}

/// 返回配置的集群节点列表 JSON，供前端渲染节点选择复选框
fn sendClusterNodesJson(allocator: std.mem.Allocator, fd: c_int) !void {
    const zl_cfg = g_zl_cfg orelse {
        try sendJsonResponse(fd, 200, "{\"nodes\":[]}");
        return;
    };
    const endpoints = try zl_cfg.cluster.getEndpoints(allocator);
    defer allocator.free(endpoints);

    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(allocator);
    try list.appendSlice(allocator, "{\"nodes\":[");
    for (endpoints, 0..) |ep, idx| {
        if (idx > 0) try list.appendSlice(allocator, ",");
        var item_buf: [256]u8 = undefined;
        const item = try std.fmt.bufPrint(&item_buf, "{{\"ssh_host\":\"{s}\",\"bind_ip\":\"{s}\"}}", .{ ep.ssh_host, ep.bind_ip });
        try list.appendSlice(allocator, item);
    }
    try list.appendSlice(allocator, "]}");
    try sendJsonResponse(fd, 200, list.items);
}

/// P2-12: WebSocket 实时推送——/ws/realtime 端点
/// 握手成功后每 1 秒推送一次状态 JSON 帧，直到客户端断开
fn handleWsRealtime(allocator: std.mem.Allocator, fd: c_int, req: []const u8) !void {
    _ = allocator;

    // 解析 Sec-WebSocket-Key
    const key_marker = "Sec-WebSocket-Key: ";
    const key_idx = std.mem.indexOf(u8, req, key_marker) orelse {
        try sendJsonResponse(fd, 400, "{\"status\":\"error\",\"message\":\"missing WebSocket key\"}");
        return;
    };
    const key_start = key_idx + key_marker.len;
    const key_end = std.mem.indexOfScalar(u8, req[key_start..], '\r') orelse key_start + 24;
    const ws_key = req[key_start .. key_start + key_end];

    // 计算 Sec-WebSocket-Accept
    const ws_frame = @import("../proto/websocket_frame.zig");
    var sec_key: [24]u8 = [_]u8{0} ** 24;
    var expected_accept: [28]u8 = [_]u8{0} ** 28;
    const copy_len = @min(ws_key.len, 24);
    @memcpy(sec_key[0..copy_len], ws_key[0..copy_len]);
    ws_frame.computeSecWebSocketAccept(&sec_key, &expected_accept);

    // 发送 101 Switching Protocols 握手响应
    var resp_buf: [256]u8 = undefined;
    const resp = try std.fmt.bufPrint(
        &resp_buf,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
        .{expected_accept[0..28]},
    );
    _ = c.send(fd, resp.ptr, resp.len, 0);

    // 循环推送状态帧，每 1 秒一次
    while (true) {
        var json_buf: [1024]u8 = undefined;
        var json_str: []const u8 = "";

        {
            global_ui_state.lock.lock();
            defer global_ui_state.lock.unlock();

            var active_qps: f64 = 0.0;
            var active_p99: f64 = 0.0;
            var active_conns: usize = 0;
            var active_errors: u64 = 0;
            var active_elapsed: f64 = 0.0;

            if (global_ui_state.job_count > 0) {
                const last_job = &global_ui_state.jobs[global_ui_state.job_count - 1];
                active_qps = last_job.qps;
                active_p99 = last_job.p99_ms;
                active_conns = last_job.concurrency;
                active_errors = last_job.errors;
                active_elapsed = last_job.elapsed_s;
            }

            json_str = std.fmt.bufPrint(&json_buf,
                \\{{"running":{any},"qps":{d:.2},"p99_ms":{d:.2},"conns":{d},"errors":{d},"elapsed_s":{d:.1}}}
            , .{
                global_ui_state.running,
                active_qps,
                active_p99,
                active_conns,
                active_errors,
                active_elapsed,
            }) catch break;
        }

        // 编码为 WebSocket 文本帧（服务端→客户端，不 mask）
        const header = ws_frame.FrameHeader{
            .fin = true,
            .opcode = .text,
            .masked = false,
            .payload_len = json_str.len,
        };
        var frame_buf: [1100]u8 = undefined;
        const frame_len = ws_frame.encodeFrame(header, json_str, &frame_buf) catch break;

        const sent = c.send(fd, frame_buf[0..frame_len].ptr, frame_len, 0);
        if (sent <= 0) break; // 客户端断开

        // 检查客户端是否发送了 close 帧
        var peek_buf: [16]u8 = undefined;
        const peek_n = c.recv(fd, &peek_buf, peek_buf.len, c.MSG_DONTWAIT);
        if (peek_n > 0) {
            // 检查是否 close 帧（opcode 0x8）
            if (peek_n >= 1 and (peek_buf[0] & 0x0F) == 0x8) break;
        }

        // 休眠 1 秒
        time.sleepNs(1_000_000_000);
    }
}

fn sendStatusJson(allocator: std.mem.Allocator, fd: c_int) !void {
    _ = allocator;
    var json_buf: [1024]u8 = undefined;
    var json_str: []const u8 = "";

    // 锁内只做共享状态读取 + JSON 格式化（纯 CPU，无阻塞）；
    // 阻塞式 c.send 移到解锁之后，慢客户端不再占用全局锁。
    {
        global_ui_state.lock.lock();
        defer global_ui_state.lock.unlock();

        var active_qps: f64 = 0.0;
        var active_p50: f64 = 0.0;
        var active_p99: f64 = 0.0;
        var active_conns: usize = 0;
        var active_errors: u64 = 0;
        var active_dur: f64 = 0.0;
        var active_elapsed: f64 = 0.0;

        if (global_ui_state.job_count > 0) {
            const last_job = &global_ui_state.jobs[global_ui_state.job_count - 1];
            active_qps = last_job.qps;
            active_p50 = last_job.p50_ms;
            active_p99 = last_job.p99_ms;
            active_conns = last_job.concurrency;
            active_errors = last_job.errors;
            active_dur = last_job.duration_s;
            active_elapsed = last_job.elapsed_s;
        }

        const running = global_ui_state.running;
        const total_jobs = global_ui_state.job_count;

        json_str = try std.fmt.bufPrint(&json_buf,
            \\{{
            \\  "running": {any},
            \\  "qps": {d:.2},
            \\  "mb_s": 0.0,
            \\  "p50_ms": {d:.2},
            \\  "p99_ms": {d:.2},
            \\  "concurrency": {d},
            \\  "knee_conns": {d},
            \\  "errors": {d},
            \\  "error_rate": 0.0,
            \\  "elapsed_s": {d:.1},
            \\  "total_duration_s": {d:.1},
            \\  "total_jobs": {d}
            \\}}
        , .{
            running,
            active_qps,
            active_p50,
            active_p99,
            active_conns,
            active_conns,
            active_errors,
            active_elapsed,
            active_dur,
            total_jobs,
        });
    }

    try sendJsonResponse(fd, 200, json_str);
}

fn sendJobListJson(allocator: std.mem.Allocator, fd: c_int) !void {
    // 动态缓冲：单条含最长 256B 的 target_url，MAX_JOBS=32 时总长可超 16KB；
    // 原先 8KB 定长缓冲写满后整条响应丢失（error.NoSpaceLeft），故按实际长度扩容。
    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(allocator);

    // 锁内把共享 job 数据序列化（纯 CPU，无阻塞 I/O）；解锁后再发送响应。
    {
        global_ui_state.lock.lock();
        defer global_ui_state.lock.unlock();

        try list.appendSlice(allocator, "[\n");

        const count = global_ui_state.job_count;
        for (0..count) |i| {
            const j = &global_ui_state.jobs[i];
            // P1-5: 转义用户输入字段防 JSON 注入
            const escaped_id = try escapeJsonString(allocator, j.id());
            defer allocator.free(escaped_id);
            const escaped_project = try escapeJsonString(allocator, j.project());
            defer allocator.free(escaped_project);
            const escaped_url = try escapeJsonString(allocator, j.targetUrl());
            defer allocator.free(escaped_url);
            const escaped_scenario = try escapeJsonString(allocator, j.scenario());
            defer allocator.free(escaped_scenario);
            const item_str = try std.fmt.allocPrint(allocator,
                \\  {{
                \\    "job_id": "{s}",
                \\    "project": "{s}",
                \\    "target_url": "{s}",
                \\    "scenario": "{s}",
                \\    "concurrency": {d},
                \\    "duration_s": {d:.1},
                \\    "status": "{s}",
                \\    "sla_pass": {any},
                \\    "qps": {d:.1},
                \\    "p50_ms": {d:.2},
                \\    "p99_ms": {d:.2},
                \\    "errors": {d}
                \\  }}{s}
                \\
            , .{
                escaped_id,
                escaped_project,
                escaped_url,
                escaped_scenario,
                j.concurrency,
                j.duration_s,
                j.status.asString(),
                j.sla_pass,
                j.qps,
                j.p50_ms,
                j.p99_ms,
                j.errors,
                if (i + 1 < count) "," else "",
            });
            defer allocator.free(item_str);
            try list.appendSlice(allocator, item_str);
        }
        try list.appendSlice(allocator, "]\n");
    }

    try sendJsonResponse(fd, 200, list.items);
}

fn handleJobDetailRoute(allocator: std.mem.Allocator, fd: c_int, path: []const u8) !void {
    var prefix_len: usize = 0;
    if (std.mem.startsWith(u8, path, "/api/v1/jobs/")) {
        prefix_len = 13;
    } else if (std.mem.startsWith(u8, path, "/api/jobs/")) {
        prefix_len = 10;
    } else return sendNotFound(fd);

    const sub = path[prefix_len..];
    var id_end = sub.len;
    var is_md = false;
    var is_html = false;
    var is_metrics = false;

    if (std.mem.indexOf(u8, sub, "/summary.md")) |idx| {
        id_end = idx;
        is_md = true;
    } else if (std.mem.indexOf(u8, sub, "/report.html")) |idx| {
        id_end = idx;
        is_html = true;
    } else if (std.mem.indexOf(u8, sub, "/metrics")) |idx| {
        id_end = idx;
        is_metrics = true;
    }

    const req_id = sub[0..id_end];

    global_ui_state.lock.lock();
    var maybe_job: ?BenchmarkJob = null;
    for (0..global_ui_state.job_count) |i| {
        if (std.mem.eql(u8, global_ui_state.jobs[i].id(), req_id)) {
            maybe_job = global_ui_state.jobs[i];
            break;
        }
    }
    global_ui_state.lock.unlock();

    const job = maybe_job orelse return sendNotFound(fd);

    if (is_md) {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        var agg = job.last_agg orelse metrics_mod.AggregatedMetrics{};
        const meta = report_mod.ReportMetadata{
            .title = job.project(),
            .target_url = job.targetUrl(),
            .proto = "HTTP/1.1",
            .concurrency = job.concurrency,
            .duration_s = job.duration_s,
            .sla_pass = job.sla_pass,
        };
        try report_mod.markdown.writeRunMarkdown(&bw, meta, &agg);
        var header_buf: [256]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/markdown; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{bw.list.items.len});
        _ = c.send(fd, header.ptr, header.len, 0);
        _ = c.send(fd, bw.list.items.ptr, bw.list.items.len, 0);
        return;
    } else if (is_html) {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        var agg = job.last_agg orelse metrics_mod.AggregatedMetrics{};
        const meta = report_mod.ReportMetadata{
            .title = job.project(),
            .target_url = job.targetUrl(),
            .proto = "HTTP/1.1",
            .concurrency = job.concurrency,
            .duration_s = job.duration_s,
            .sla_pass = job.sla_pass,
        };
        try report_mod.html.writeRunHtml(&bw, meta, &agg);
        try sendHtmlResponse(fd, bw.list.items, false);
        return;
    } else if (is_metrics) {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        var agg = job.last_agg orelse metrics_mod.AggregatedMetrics{};
        const meta = report_mod.ReportMetadata{
            .title = job.project(),
            .target_url = job.targetUrl(),
            .proto = "HTTP/1.1",
            .concurrency = job.concurrency,
            .duration_s = job.duration_s,
            .sla_pass = job.sla_pass,
        };
        try report_mod.prometheus.writeRunPrometheus(&bw, meta, &agg);
        var header_buf: [256]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{bw.list.items.len});
        _ = c.send(fd, header.ptr, header.len, 0);
        _ = c.send(fd, bw.list.items.ptr, bw.list.items.len, 0);
        return;
    }

    var json_buf: [2048]u8 = undefined;
    // P1-5: 转义用户输入字段防 JSON 注入
    const escaped_jid = try escapeJsonString(allocator, job.id());
    defer allocator.free(escaped_jid);
    const escaped_jproject = try escapeJsonString(allocator, job.project());
    defer allocator.free(escaped_jproject);
    const escaped_jurl = try escapeJsonString(allocator, job.targetUrl());
    defer allocator.free(escaped_jurl);
    const escaped_jscenario = try escapeJsonString(allocator, job.scenario());
    defer allocator.free(escaped_jscenario);
    const json_str = try std.fmt.bufPrint(&json_buf,
        \\{{
        \\  "job_id": "{s}",
        \\  "project": "{s}",
        \\  "target_url": "{s}",
        \\  "scenario": "{s}",
        \\  "concurrency": {d},
        \\  "duration_s": {d:.1},
        \\  "status": "{s}",
        \\  "sla_pass": {any},
        \\  "sla_verdict": "{s}",
        \\  "metrics": {{
        \\    "qps": {d:.2},
        \\    "p50_ms": {d:.2},
        \\    "p90_ms": {d:.2},
        \\    "p99_ms": {d:.2},
        \\    "errors": {d},
        \\    "error_rate_pct": {d:.2},
        \\    "throughput_mb_s": {d:.2},
        \\    "total_requests": {d}
        \\  }},
        \\  "links": {{
        \\    "summary_md": "/api/v1/jobs/{s}/summary.md",
        \\    "report_html": "/api/v1/jobs/{s}/report.html",
        \\    "metrics": "/api/v1/jobs/{s}/metrics"
        \\  }}
        \\}}
    , .{
        escaped_jid,
        escaped_jproject,
        escaped_jurl,
        escaped_jscenario,
        job.concurrency,
        job.duration_s,
        job.status.asString(),
        job.sla_pass,
        if (job.sla_pass) "PASS" else "FAIL",
        job.qps,
        job.p50_ms,
        job.p90_ms,
        job.p99_ms,
        job.errors,
        job.error_rate_pct,
        job.mb_s,
        job.total_requests,
        escaped_jid,
        escaped_jid,
        escaped_jid,
    });

    try sendJsonResponse(fd, 200, json_str);
}

/// CI/CD 核心出口：阻塞式同步测试 (SLA PASS -> HTTP 200, SLA FAIL -> HTTP 412)
/// 线程入口：完整持有 fd，负责执行阻塞式压测、写回响应并关闭连接
fn runBlockingBenchmarkThread(allocator: std.mem.Allocator, fd: c_int, req: []const u8) void {
    defer allocator.free(req);
    defer _ = c.close(fd);
    serveBlockingBenchmark(allocator, fd, req) catch |err| {
        std.debug.print("WebUI blocking api error: {any}\n", .{err});
    };
}

/// P3-6: 落库前先校验字段不超过 BenchmarkJob 定长缓冲容量，
/// 避免 target_url/project/scenario 被静默截断致报表与实际压测目标不一致（fail-closed）。
fn jobSpecTooLong(spec: ParsedJobSpec) ?[]const u8 {
    const proto = comptime std.mem.zeroes(BenchmarkJob);
    if (spec.target_url.len > proto.target_url_buf.len) return "target_url";
    if (spec.project.len > proto.project_buf.len) return "project";
    if (spec.scenario.len > proto.scenario_buf.len) return "scenario";
    return null;
}

/// b5f: 目标白名单 + 云元数据地址拦截。返回 null 表示放行，否则是拒绝原因。
/// 拒绝原因必须回给调用方——CI 里只看到 "400" 无法定位是哪里配错了。
fn targetRejection(url: []const u8) ?[]const u8 {
    return switch (security.checkTarget(url, security.envAllowlist())) {
        .allowed => null,
        .bad_scheme => "unsupported scheme (expect http/https/ws/wss/grpc/grpcs)",
        .metadata_endpoint => "cloud metadata / link-local endpoint is blocked",
        .not_allowlisted => "target host not in ZLBENCH_TARGET_ALLOWLIST",
    };
}

fn prepareConfigForUrl(allocator: std.mem.Allocator, url: []const u8, concurrency: usize, duration_s: f64) !cli.Config {
    var cfg = cli.Config{
        .connections = concurrency,
        .duration_s = duration_s,
        .threads = @max(1, @min(concurrency, std.Thread.getCpuCount() catch 4)),
    };
    errdefer cfg.deinit(allocator);

    cfg.url = try cli.ParsedUrl.parse(url);
    cfg.target_ip = cfg.url.host;
    cfg.is_ipv6 = cfg.url.is_ipv6;

    if (cli.resolveHostDual(allocator, cfg.url.host, false)) |res| {
        cfg.target_ip = res.ip;
        cfg.target_ip_owned = res.ip;
        if (res.family == .ipv6) cfg.is_ipv6 = true;
    } else |_| {}

    if (cfg.proto == .auto) {
        if (std.mem.eql(u8, cfg.url.scheme, "ws") or std.mem.eql(u8, cfg.url.scheme, "wss")) {
            cfg.proto = .ws;
        } else if (std.mem.eql(u8, cfg.url.scheme, "grpc") or std.mem.eql(u8, cfg.url.scheme, "grpcs")) {
            cfg.proto = .grpc;
        } else if (cfg.url.is_tls) {
            cfg.proto = .h2;
        } else {
            cfg.proto = .h1;
        }
    }

    return cfg;
}

fn serveBlockingBenchmark(allocator: std.mem.Allocator, fd: c_int, req: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const job_spec = parseJobSpecFromHttp(arena.allocator(), req);
    if (jobSpecTooLong(job_spec)) |field| {
        var ebuf: [160]u8 = undefined;
        const emsg = std.fmt.bufPrint(&ebuf, "{{\"status\":\"error\",\"message\":\"field exceeds storage limit: {s}\"}}", .{field}) catch
            "{{\"status\":\"error\",\"message\":\"field exceeds storage limit\"}}";
        try sendJsonResponse(fd, 400, emsg);
        return;
    }
    if (targetRejection(job_spec.target_url)) |reason| {
        var ebuf: [256]u8 = undefined;
        const emsg = std.fmt.bufPrint(&ebuf, "{{\"status\":\"error\",\"message\":\"target rejected: {s}\"}}", .{reason}) catch
            "{{\"status\":\"error\",\"message\":\"target rejected\"}}";
        try sendJsonResponse(fd, 400, emsg);
        return;
    }

    var raw_cfg = prepareConfigForUrl(allocator, job_spec.target_url, job_spec.concurrency, job_spec.duration_s) catch {
        try sendJsonResponse(fd, 400, "{\"status\":\"error\",\"message\":\"Invalid target_url\"}");
        return;
    };
    defer raw_cfg.deinit(allocator);

    const agg = runner.runEngine(allocator, raw_cfg, true) catch {
        try sendJsonResponse(fd, 500, "{\"status\":\"error\",\"message\":\"Engine execution failed\"}");
        return;
    };

    const p50_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0 else 0.0;
    const p90_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(90.0))) / 1_000_000.0 else 0.0;
    const p99_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0 else 0.0;
    const err_count = agg.requests_failed + agg.errors_connect + agg.errors_timeout;
    const total_reqs = agg.requests_completed + err_count;
    const error_rate_pct = if (total_reqs > 0) (@as(f64, @floatFromInt(err_count)) * 100.0) / @as(f64, @floatFromInt(total_reqs)) else 0.0;

    // SLA 判定
    const sla_pass = (agg.requests_completed > 0) and
        (agg.qps >= job_spec.min_qps) and
        (p99_ms <= job_spec.max_p99_ms) and
        (error_rate_pct <= job_spec.max_error_rate);

    // 记录到全局历史队列
    global_ui_state.lock.lock();
    const job_num = global_ui_state.next_id;
    global_ui_state.next_id += 1;
    const slot = global_ui_state.job_count % MAX_JOBS;
    var j = &global_ui_state.jobs[slot];
    if (global_ui_state.job_count < MAX_JOBS) global_ui_state.job_count += 1;

    var id_buf: [32]u8 = undefined;
    const id_str = std.fmt.bufPrint(&id_buf, "job-{d}", .{job_num}) catch "job-0";
    j.job_id_len = @min(id_str.len, j.job_id_buf.len);
    @memcpy(j.job_id_buf[0..j.job_id_len], id_str[0..j.job_id_len]);

    j.project_len = @min(job_spec.project.len, j.project_buf.len);
    @memcpy(j.project_buf[0..j.project_len], job_spec.project[0..j.project_len]);

    j.target_url_len = @min(job_spec.target_url.len, j.target_url_buf.len);
    @memcpy(j.target_url_buf[0..j.target_url_len], job_spec.target_url[0..j.target_url_len]);

    j.scenario_len = @min(job_spec.scenario.len, j.scenario_buf.len);
    @memcpy(j.scenario_buf[0..j.scenario_len], job_spec.scenario[0..j.scenario_len]);

    j.concurrency = job_spec.concurrency;
    j.duration_s = job_spec.duration_s;
    j.max_p99_ms = job_spec.max_p99_ms;
    j.min_qps = job_spec.min_qps;
    j.max_error_rate = job_spec.max_error_rate;
    j.status = .COMPLETED;
    j.sla_pass = sla_pass;
    j.qps = agg.qps;
    j.mb_s = agg.throughput_mb_s;
    j.p50_ms = p50_ms;
    j.p90_ms = p90_ms;
    j.p99_ms = p99_ms;
    j.errors = err_count;
    j.error_rate_pct = error_rate_pct;
    j.total_requests = total_reqs;
    j.last_agg = agg;
    global_ui_state.lock.unlock();

    var json_buf: [2048]u8 = undefined;
    const json_str = try std.fmt.bufPrint(&json_buf,
        \\{{
        \\  "status": "COMPLETED",
        \\  "job_id": "{s}",
        \\  "project": "{s}",
        \\  "target_url": "{s}",
        \\  "sla_pass": {any},
        \\  "sla_verdict": "{s}",
        \\  "exit_code": {d},
        \\  "metrics": {{
        \\    "qps": {d:.2},
        \\    "p50_ms": {d:.2},
        \\    "p90_ms": {d:.2},
        \\    "p99_ms": {d:.2},
        \\    "errors": {d},
        \\    "error_rate_pct": {d:.2},
        \\    "throughput_mb_s": {d:.2},
        \\    "total_requests": {d}
        \\  }},
        \\  "links": {{
        \\    "summary_md": "/api/v1/jobs/{s}/summary.md",
        \\    "report_html": "/api/v1/jobs/{s}/report.html",
        \\    "metrics": "/api/v1/jobs/{s}/metrics"
        \\  }}
        \\}}
    , .{
        id_str,
        job_spec.project,
        job_spec.target_url,
        sla_pass,
        if (sla_pass) "PASS" else "FAIL",
        if (sla_pass) @as(i32, 0) else @as(i32, 2),
        agg.qps,
        p50_ms,
        p90_ms,
        p99_ms,
        err_count,
        error_rate_pct,
        agg.throughput_mb_s,
        total_reqs,
        id_str,
        id_str,
        id_str,
    });

    const http_status: u16 = if (sla_pass) 200 else 412;
    try sendJsonResponse(fd, http_status, json_str);
}

fn handleAsyncJobSubmit(allocator: std.mem.Allocator, fd: c_int, req: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const job_spec = parseJobSpecFromHttp(arena.allocator(), req);
    if (jobSpecTooLong(job_spec)) |field| {
        var ebuf: [160]u8 = undefined;
        const emsg = std.fmt.bufPrint(&ebuf, "{{\"status\":\"error\",\"message\":\"field exceeds storage limit: {s}\"}}", .{field}) catch
            "{{\"status\":\"error\",\"message\":\"field exceeds storage limit\"}}";
        try sendJsonResponse(fd, 400, emsg);
        return;
    }
    if (targetRejection(job_spec.target_url)) |reason| {
        var ebuf: [256]u8 = undefined;
        const emsg = std.fmt.bufPrint(&ebuf, "{{\"status\":\"error\",\"message\":\"target rejected: {s}\"}}", .{reason}) catch
            "{{\"status\":\"error\",\"message\":\"target rejected\"}}";
        try sendJsonResponse(fd, 400, emsg);
        return;
    }

    global_ui_state.lock.lock();
    if (global_ui_state.running) {
        global_ui_state.lock.unlock();
        try sendJsonResponse(fd, 429, "{\"status\":\"error\",\"message\":\"Another benchmark is already running\"}");
        return;
    }

    const job_num = global_ui_state.next_id;
    global_ui_state.next_id += 1;
    const slot = global_ui_state.job_count % MAX_JOBS;
    var j = &global_ui_state.jobs[slot];
    if (global_ui_state.job_count < MAX_JOBS) global_ui_state.job_count += 1;

    var id_buf: [32]u8 = undefined;
    const id_str = std.fmt.bufPrint(&id_buf, "job-{d}", .{job_num}) catch "job-0";
    j.job_id_len = @min(id_str.len, j.job_id_buf.len);
    @memcpy(j.job_id_buf[0..j.job_id_len], id_str[0..j.job_id_len]);

    j.project_len = @min(job_spec.project.len, j.project_buf.len);
    @memcpy(j.project_buf[0..j.project_len], job_spec.project[0..j.project_len]);

    j.target_url_len = @min(job_spec.target_url.len, j.target_url_buf.len);
    @memcpy(j.target_url_buf[0..j.target_url_len], job_spec.target_url[0..j.target_url_len]);

    j.scenario_len = @min(job_spec.scenario.len, j.scenario_buf.len);
    @memcpy(j.scenario_buf[0..j.scenario_len], job_spec.scenario[0..j.scenario_len]);

    j.concurrency = job_spec.concurrency;
    j.duration_s = job_spec.duration_s;
    j.max_p99_ms = job_spec.max_p99_ms;
    j.min_qps = job_spec.min_qps;
    j.max_error_rate = job_spec.max_error_rate;
    j.status = .RUNNING;
    j.sla_pass = false;

    global_ui_state.running = true;
    global_ui_state.stop_requested = false;
    global_ui_state.lock.unlock();

    // 关键修复：job_spec.target_url 指向本帧 arena/req_buf，线程稍后读取即悬垂。
    // 必须在 spawn 前把 url 复制到长生命周期堆，由工作线程负责释放。
    const url_owned = allocator.dupe(u8, job_spec.target_url) catch {
        global_ui_state.lock.lock();
        global_ui_state.running = false;
        global_ui_state.jobs[slot].status = .FAILED;
        global_ui_state.lock.unlock();
        return error.OutOfMemory;
    };

    // 将 nodes 数组也复制到长生命周期堆（线程需要异步读取）
    var nodes_owned: ?[][]const u8 = null;
    if (job_spec.distributed and job_spec.nodes.len > 0) {
        nodes_owned = allocator.alloc([]const u8, job_spec.nodes.len) catch null;
        if (nodes_owned) |owned| {
            var dup_ok = true;
            for (job_spec.nodes, 0..) |n, idx| {
                owned[idx] = allocator.dupe(u8, n) catch {
                    // 释放已 dup 的
                    for (0..idx) |k| allocator.free(owned[k]);
                    dup_ok = false;
                    break;
                };
            }
            if (!dup_ok) {
                allocator.free(owned);
                nodes_owned = null;
            }
        }
    }

    _ = std.Thread.spawn(.{}, runAsyncJobWorker, .{ allocator, slot, url_owned, job_spec.concurrency, job_spec.duration_s, job_spec.max_p99_ms, job_spec.min_qps, job_spec.max_error_rate, job_spec.distributed, nodes_owned }) catch {
        allocator.free(url_owned);
        if (nodes_owned) |owned| {
            for (owned) |n| allocator.free(n);
            allocator.free(owned);
        }
        global_ui_state.lock.lock();
        global_ui_state.running = false;
        global_ui_state.jobs[slot].status = .FAILED;
        global_ui_state.lock.unlock();
        try sendJsonResponse(fd, 500, "{\"status\":\"error\",\"message\":\"Failed to spawn worker\"}");
        return;
    };

    var resp_buf: [512]u8 = undefined;
    const resp_json = try std.fmt.bufPrint(&resp_buf,
        \\{{
        \\  "status": "ok",
        \\  "job_id": "{s}",
        \\  "project": "{s}",
        \\  "state": "RUNNING",
        \\  "poll_url": "/api/v1/jobs/{s}"
        \\}}
    , .{ id_str, job_spec.project, id_str });

    try sendJsonResponse(fd, 201, resp_json);
}

fn runAsyncJobWorker(allocator: std.mem.Allocator, slot: usize, url: []const u8, conns: usize, dur: f64, max_p99: f64, min_qps: f64, max_err: f64, distributed: bool, nodes: ?[][]const u8) void {
    // url 是 handleAsyncJobSubmit 为本线程专门 dupe 的堆拷贝，线程负责释放
    defer allocator.free(url);
    // nodes 同理：如非空则由线程负责逐个释放后释放数组
    defer if (nodes) |owned| {
        for (owned) |n| allocator.free(n);
        allocator.free(owned);
    };

    var raw_cfg = prepareConfigForUrl(allocator, url, conns, dur) catch {
        global_ui_state.lock.lock();
        global_ui_state.running = false;
        global_ui_state.jobs[slot].status = .FAILED;
        global_ui_state.lock.unlock();
        return;
    };
    defer raw_cfg.deinit(allocator);

    // 分布式模式：通过 SSH 远程发压机执行；非分布式：本地引擎直打
    const agg = if (distributed) blk: {
        var zl_cfg = config_mod.ZlbenchConfig.loadDefaultOrFile(allocator, null) catch {
            global_ui_state.lock.lock();
            global_ui_state.running = false;
            global_ui_state.jobs[slot].status = .FAILED;
            global_ui_state.lock.unlock();
            return;
        };
        defer zl_cfg.deinit();

        // 设置 CLI 级别的节点过滤
        raw_cfg.distributed = true;
        if (nodes) |owned| {
            if (owned.len > 0) {
                raw_cfg.selected_nodes = owned;
            }
        }
        break :blk cluster.runDistributed(allocator, zl_cfg, raw_cfg, true) catch {
            global_ui_state.lock.lock();
            global_ui_state.running = false;
            global_ui_state.jobs[slot].status = .FAILED;
            global_ui_state.lock.unlock();
            return;
        };
    } else runner.runEngine(allocator, raw_cfg, true) catch {
        global_ui_state.lock.lock();
        global_ui_state.running = false;
        global_ui_state.jobs[slot].status = .FAILED;
        global_ui_state.lock.unlock();
        return;
    };

    const p50_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0 else 0.0;
    const p90_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(90.0))) / 1_000_000.0 else 0.0;
    const p99_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0 else 0.0;
    const err_count = agg.requests_failed + agg.errors_connect + agg.errors_timeout;
    const total_reqs = agg.requests_completed + err_count;
    const error_rate_pct = if (total_reqs > 0) (@as(f64, @floatFromInt(err_count)) * 100.0) / @as(f64, @floatFromInt(total_reqs)) else 0.0;

    const sla_pass = (agg.requests_completed > 0) and
        (agg.qps >= min_qps) and
        (p99_ms <= max_p99) and
        (error_rate_pct <= max_err);

    global_ui_state.lock.lock();
    global_ui_state.running = false;
    var j = &global_ui_state.jobs[slot];
    j.status = .COMPLETED;
    j.sla_pass = sla_pass;
    j.qps = agg.qps;
    j.mb_s = agg.throughput_mb_s;
    j.p50_ms = p50_ms;
    j.p90_ms = p90_ms;
    j.p99_ms = p99_ms;
    j.errors = err_count;
    j.error_rate_pct = error_rate_pct;
    j.total_requests = total_reqs;
    j.elapsed_s = dur;
    j.last_agg = agg;
    global_ui_state.lock.unlock();
}

const ParsedJobSpec = struct {
    project: []const u8 = "default-service",
    target_url: []const u8 = "http://192.168.2.148:8080/",
    scenario: []const u8 = "blast",
    concurrency: usize = 1000,
    duration_s: f64 = 10.0,
    max_p99_ms: f64 = 25.0,
    min_qps: f64 = 100.0,
    max_error_rate: f64 = 0.5,
    distributed: bool = false,
    nodes: []const []const u8 = &.{}, // 选中的节点 ssh_host IP 列表
};

/// 从 HTTP body 提取 JSON 对象文本（容忍前后 header/换行），用于 std.json 解析
fn extractJsonObject(body: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, body, '{') orelse return null;
    const end = std.mem.lastIndexOfScalar(u8, body, '}') orelse return null;
    if (end <= start) return null;
    return body[start .. end + 1];
}

fn jsonStr(obj: std.json.ObjectMap, a: std.mem.Allocator, keys: []const []const u8, dflt: []const u8) []const u8 {
    for (keys) |k| {
        if (obj.get(k)) |v| if (v == .string and v.string.len > 0) {
            return a.dupe(u8, v.string) catch dflt;
        };
    }
    return dflt;
}

fn jsonNum(obj: std.json.ObjectMap, key: []const u8, dflt: f64) f64 {
    const v = obj.get(key) orelse return dflt;
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch dflt,
        else => dflt,
    };
}

/// 基于 std.json 的稳健解析（旧实现用 indexOf 手工切分，转义/嵌套/字段顺序稍变即错位）。
/// 字符串结果复制到 allocator（调用方用 arena 统一管理生命周期），杜绝悬垂与越界。
fn parseJobSpecFromHttp(allocator: std.mem.Allocator, req: []const u8) ParsedJobSpec {
    var spec = ParsedJobSpec{};
    const body_idx = std.mem.indexOf(u8, req, "\r\n\r\n") orelse return spec;
    const body = req[body_idx + 4 ..];
    const json_text = extractJsonObject(body) orelse return spec;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_text, .{}) catch return spec;
    defer parsed.deinit();
    if (parsed.value != .object) return spec;
    const obj = parsed.value.object;

    spec.project = jsonStr(obj, allocator, &.{"project"}, spec.project);
    spec.target_url = jsonStr(obj, allocator, &.{ "target_url", "url" }, spec.target_url);
    spec.scenario = jsonStr(obj, allocator, &.{"scenario"}, spec.scenario);

    const conc = jsonNum(obj, "concurrency", 0);
    if (conc > 0) spec.concurrency = @intFromFloat(conc);
    spec.duration_s = jsonNum(obj, "duration_s", spec.duration_s);
    spec.max_p99_ms = jsonNum(obj, "max_p99_ms", spec.max_p99_ms);
    spec.min_qps = jsonNum(obj, "min_qps", spec.min_qps);
    spec.max_error_rate = jsonNum(obj, "max_error_rate", spec.max_error_rate);

    // 解析 distributed 标志
    if (obj.get("distributed")) |v| {
        if (v == .bool) spec.distributed = v.bool;
    }

    // 解析 nodes 数组（节点 ssh_host IP 列表）
    if (obj.get("nodes")) |v| {
        if (v == .array) {
            var node_list: std.ArrayListUnmanaged([]const u8) = .empty;
            for (v.array.items) |item| {
                if (item == .string and item.string.len > 0) {
                    const dup = allocator.dupe(u8, item.string) catch continue;
                    node_list.append(allocator, dup) catch {
                        allocator.free(dup);
                        break;
                    };
                }
            }
            if (node_list.items.len > 0) {
                spec.nodes = node_list.toOwnedSlice(allocator) catch &.{};
            }
        }
    }

    return spec;
}

fn sendExportResponse(allocator: std.mem.Allocator, fd: c_int, path: []const u8) !void {
    global_ui_state.lock.lock();
    var maybe_agg: ?metrics_mod.AggregatedMetrics = null;
    var target_url: []const u8 = "http://192.168.2.148:8080/";
    var project_name: []const u8 = "ZLBench WebUI Live Report";
    if (global_ui_state.job_count > 0) {
        const last = &global_ui_state.jobs[global_ui_state.job_count - 1];
        maybe_agg = last.last_agg;
        target_url = last.targetUrl();
        project_name = last.project();
    }
    global_ui_state.lock.unlock();

    var agg = maybe_agg orelse metrics_mod.AggregatedMetrics{};
    const meta = report_mod.ReportMetadata{
        .title = project_name,
        .target_url = target_url,
        .proto = "HTTP/1.1",
        .concurrency = agg.concurrency,
        .duration_s = agg.duration_s,
        .sla_pass = agg.requests_failed == 0,
    };

    if (std.mem.indexOf(u8, path, "prom") != null or std.mem.indexOf(u8, path, "metrics") != null) {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        try report_mod.prometheus.writeRunPrometheus(&bw, meta, &agg);
        var header_buf: [256]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{bw.list.items.len});
        _ = c.send(fd, header.ptr, header.len, 0);
        _ = c.send(fd, bw.list.items.ptr, bw.list.items.len, 0);
    } else {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        try report_mod.html.writeRunHtml(&bw, meta, &agg);
        try sendHtmlResponse(fd, bw.list.items, false);
    }
}

test "Mutex and WebUI static asset validity" {
    var lock = FutexMutex{};
    lock.lock();
    lock.unlock();

    // Verify embedded SPA assets
    try std.testing.expect(static.INDEX_HTML.len > 1000);
    try std.testing.expect(std.mem.indexOf(u8, static.INDEX_HTML, "ZLBench Platform") != null);
    try std.testing.expect(std.mem.indexOf(u8, static.INDEX_HTML, "perfCanvas") != null);
    try std.testing.expect(std.mem.indexOf(u8, static.INDEX_HTML, "/api/status") != null);
}

test "escapeJsonString escapes quotes and backslashes" {
    const allocator = std.testing.allocator;
    const escaped = try escapeJsonString(allocator, "hello\"world\\test");
    defer allocator.free(escaped);
    try std.testing.expectEqualStrings("hello\\\"world\\\\test", escaped);
}

test "escapeJsonString escapes control characters" {
    const allocator = std.testing.allocator;
    const escaped = try escapeJsonString(allocator, "a\nb\rc\td");
    defer allocator.free(escaped);
    try std.testing.expectEqualStrings("a\\nb\\rc\\td", escaped);
}

test "escapeJsonString passes through normal text" {
    const allocator = std.testing.allocator;
    const escaped = try escapeJsonString(allocator, "normal text 123");
    defer allocator.free(escaped);
    try std.testing.expectEqualStrings("normal text 123", escaped);
}
