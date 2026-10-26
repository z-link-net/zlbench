const std = @import("std");
const time = @import("../stats/time.zig");
const cli = @import("../cli.zig");
const metrics_mod = @import("../stats/metrics.zig");
const security = @import("../security/guard.zig");

pub const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("arpa/inet.h");
    @cInclude("unistd.h");
    @cInclude("fcntl.h");
    @cInclude("errno.h");
    @cInclude("stdlib.h");
    @cInclude("sys/time.h");
});

pub const AgentTaskStatus = enum {
    IDLE,
    SCHEDULED,
    RUNNING,
    COMPLETED,
    FAILED,
};

/// 已调度任务在等待 T0 栅栏时的停止哨兵（全局，供 task/stop 置位）
var g_stop_requested = std.atomic.Value(bool).init(false);

pub const AgentState = struct {
    port: u16 = 9091,
    status: AgentTaskStatus = .IDLE,
    running: bool = false,
    t0_timestamp_ns: u64 = 0,
    concurrency: usize = 0,
    duration_s: f64 = 0,
    qps: f64 = 0.0,
    /// 最近一次任务的完整 run JSON 报告（含 latency_buckets / latency_stats）。
    /// 只回传 p50/p99 会让编排侧退化到"4 点重建分布"，分位必然失真。
    report_buf: [16384]u8 = undefined,
    report_len: usize = 0,
    p50_ms: f64 = 0.0,
    p99_ms: f64 = 0.0,
    errors: u64 = 0,
    lock: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // P3-16: Agent 鉴权 Token
    api_token: ?[]const u8 = null,

    pub fn acquire(self: *AgentState) void {
        while (self.lock.swap(true, .acquire)) {
            std.atomic.spinLoopHint();
        }
    }
    pub fn release(self: *AgentState) void {
        self.lock.store(false, .release);
    }
};

pub var global_agent_state = AgentState{};

/// 启动常驻轻量 Daemon Agent（监听端口，提供 RPC 控制面）
pub fn startAgentDaemon(allocator: std.mem.Allocator, bind_ip: []const u8, port: u16) !void {
    global_agent_state.port = port;

    // P3-16: 从环境变量加载 API Token 进行鉴权
    if (c.getenv("ZLBENCH_API_TOKEN")) |token_ptr| {
        const token = std.mem.span(token_ptr);
        if (token.len > 0) {
            global_agent_state.api_token = allocator.dupe(u8, token) catch null;
            if (global_agent_state.api_token != null) {
                std.debug.print("Security:           [OK] API Token loaded from ZLBENCH_API_TOKEN env ({d} bytes)\n", .{token.len});
            }
        }
    }
    // --host 同时作用于 ui/agent：agent_bind_ip 此前是死配置（永远绑 ::），此处补齐口径。
    const bind_all = std.mem.eql(u8, bind_ip, "0.0.0.0") or std.mem.eql(u8, bind_ip, "::") or bind_ip.len == 0;

    // b5f: 非回环绑定 + 无令牌 = 任何人都能远程驱动这台机器对外发压（也可当内网跳板）。
    // 跨机调度的正常姿势是 export ZLBENCH_API_TOKEN 后再 --host <内网IP>，因此直接拒绝启动。
    if (!security.isLoopbackBind(bind_ip) and global_agent_state.api_token == null) {
        std.debug.print(
            "Security:           [FATAL] agent 绑定 {s} 但 ZLBENCH_API_TOKEN 未设置 —— 拒绝启动。\n" ++
                "                    仅本机测试：--host 127.0.0.1；跨机调度：export ZLBENCH_API_TOKEN=<token> 后再 --host <内网IP>\n",
            .{if (bind_ip.len == 0) "::" else bind_ip},
        );
        return error.MissingApiToken;
    }

    const sock_fd = c.socket(c.AF_INET6, c.SOCK_STREAM, 0);
    if (sock_fd < 0) return error.SocketCreationFailed;
    defer _ = c.close(sock_fd);

    const reuse: c_int = 1;
    _ = c.setsockopt(sock_fd, c.SOL_SOCKET, c.SO_REUSEADDR, &reuse, @sizeOf(c_int));
    // 双栈监听：IPv4 客户端经 ::ffff:x.x.x.x 也可连入。
    // 失败即意味着 IPv4 静默不可达，必须显式告警而不是忽略返回值。
    var v6only: c_int = 0;
    if (c.setsockopt(sock_fd, c.IPPROTO_IPV6, c.IPV6_V6ONLY, &v6only, @sizeOf(c_int)) != 0) {
        std.debug.print("WARN: Agent 关闭 IPV6_V6ONLY 失败，IPv4 控制器可能不可达（检查 net.ipv6.bindv6only）\n", .{});
    }

    var server_addr: c.sockaddr_in6 = std.mem.zeroes(c.sockaddr_in6);
    server_addr.sin6_family = c.AF_INET6;
    server_addr.sin6_port = std.mem.nativeToBig(u16, port);
    server_addr.sin6_addr = std.mem.zeroes(c.in6_addr); // 默认 :: 同时收 IPv4/IPv6
    if (!bind_all) {
        var v4: c.in_addr = undefined;
        var host_buf: [64]u8 = undefined;
        const host_z = std.fmt.bufPrintZ(&host_buf, "{s}", .{bind_ip}) catch return error.BindAddressTooLong;
        if (c.inet_pton(c.AF_INET6, host_z.ptr, &server_addr.sin6_addr) != 1) {
            if (c.inet_pton(c.AF_INET, host_z.ptr, &v4) == 1 and v4.s_addr != 0) {
                // IPv4 绑定经 ::ffff:a.b.c.d 映射进双栈套接字
                server_addr.sin6_addr = std.mem.zeroes(c.in6_addr);
                var mapped_buf: [80]u8 = undefined;
                const mapped_z = std.fmt.bufPrintZ(&mapped_buf, "::ffff:{s}", .{bind_ip}) catch return error.BindAddressTooLong;
                _ = c.inet_pton(c.AF_INET6, mapped_z.ptr, &server_addr.sin6_addr);
            } else {
                return error.InvalidBindAddress;
            }
        }
    }

    if (c.bind(sock_fd, @ptrCast(&server_addr), @sizeOf(c.sockaddr_in6)) < 0) {
        return error.BindFailed;
    }

    if (c.listen(sock_fd, 256) < 0) {
        return error.ListenFailed;
    }

    var bind_buf: [80]u8 = undefined;
    const bind_desc = blk: {
        if (bind_all) break :blk "[::]";
        if (std.mem.indexOfScalar(u8, bind_ip, ':') != null) {
            break :blk std.fmt.bufPrint(&bind_buf, "[{s}]", .{bind_ip}) catch bind_ip;
        }
        break :blk bind_ip;
    };
    std.debug.print(
        \\===================================================================
        \\ZLBench Daemon Agent (load generator)
        \\===================================================================
        \\Agent RPC Bind:    {s}:{d}
        \\Capability:        T0 nanosecond barrier dispatch (runs the real engine via self subprocess)
        \\Note:              dispatch returns 202 ACCEPTED once a worker is scheduled;
        \\                    real metrics are produced only after the run completes.
        \\Status:            Online & Listening for Controller RPC
        \\===================================================================
        \\
    , .{ bind_desc, port });
    if (global_agent_state.api_token != null) {
        std.debug.print("Security:           Bearer token auth ENABLED\n", .{});
    } else {
        std.debug.print("Security:           token auth OFF (loopback-only bind)\n", .{});
    }
    const allowlist = security.envAllowlist();
    if (allowlist.len == 0) {
        std.debug.print("Security:           target allowlist: OFF (set ZLBENCH_TARGET_ALLOWLIST to restrict dispatch targets)\n", .{});
    } else {
        std.debug.print("Security:           target allowlist: {s}\n", .{allowlist});
    }
    if (bind_all) {
        std.debug.print("Security:           [WARNING] Agent RPC 监听全部接口 (::/0.0.0.0)，网络内可达；" ++
            "受控网络外请加 --host <内网IP> 并用防火墙限制端口\n", .{});
    }

    var client_addr: c.sockaddr_storage = std.mem.zeroes(c.sockaddr_storage);
    var client_len: c.socklen_t = @sizeOf(c.sockaddr_storage);

    while (true) {
        const client_fd = c.accept(sock_fd, @ptrCast(&client_addr), &client_len);
        if (client_fd < 0) {
            time.sleepNs(10_000_000);
            continue;
        }
        // 读/写超时保护：防止 hung/静默控制器 RPC 客户端阻塞单线程 accept 循环。
        const rcv_tv = c.timeval{ .tv_sec = 10, .tv_usec = 0 };
        _ = c.setsockopt(client_fd, c.SOL_SOCKET, c.SO_RCVTIMEO, &rcv_tv, @sizeOf(c.timeval));
        // 发送超时：对端不读时 send 最多阻塞 10s，避免单线程 accept 循环被拖死。
        const snd_tv = c.timeval{ .tv_sec = 10, .tv_usec = 0 };
        _ = c.setsockopt(client_fd, c.SOL_SOCKET, c.SO_SNDTIMEO, &snd_tv, @sizeOf(c.timeval));

        handleAgentRpc(allocator, client_fd) catch {};
    }
}

const TaskSpec = struct {
    target_url: []const u8 = "",
    concurrency: usize = 1000,
    threads: usize = 0,
    duration_s: f64 = 10.0,
    streams: usize = 1,
    proto: []const u8 = "",
    t0_ns: u64 = 0,
    /// 其余 CLI 参数统一透传（--method/--data/--rate/--pipeline/--header/...），
    /// 避免 Agent 侧字段白名单化导致分布式参数静默丢失。
    extra_args: []const []const u8 = &.{},
};

/// 解析 dispatch body（std.json，fail-closed：非法 JSON 或缺 target_url 返回 null）
fn parseTaskSpec(allocator: std.mem.Allocator, req: []const u8) ?TaskSpec {
    const body_idx = std.mem.indexOf(u8, req, "\r\n\r\n") orelse return null;
    const body = req[body_idx + 4 ..];
    const start = std.mem.indexOfScalar(u8, body, '{') orelse return null;
    const end = std.mem.lastIndexOfScalar(u8, body, '}') orelse return null;
    if (end <= start) return null;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body[start .. end + 1], .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;

    var spec = TaskSpec{};
    const url_keys = [_][]const u8{ "target_url", "url" };
    for (url_keys) |k| {
        if (obj.get(k)) |v| if (v == .string and v.string.len > 0) {
            spec.target_url = allocator.dupe(u8, v.string) catch return null;
        };
    }
    if (spec.target_url.len == 0) return null;

    if (obj.get("proto")) |v| {
        if (v == .string and v.string.len > 0) spec.proto = v.string;
    }
    spec.concurrency = numField(obj, "concurrency", spec.concurrency);
    spec.threads = numField(obj, "threads", spec.threads);
    spec.streams = numField(obj, "streams", spec.streams);
    spec.duration_s = numFloatField(obj, "duration_s", spec.duration_s);
    spec.t0_ns = numField(obj, "t0_ns", @as(usize, 0));

    if (obj.get("extra_args")) |v| {
        if (v == .array and v.array.items.len > 0) {
            const items = allocator.alloc([]const u8, v.array.items.len) catch return null;
            var n: usize = 0;
            for (v.array.items) |item| {
                if (item != .string) continue;
                items[n] = allocator.dupe(u8, item.string) catch return null;
                n += 1;
            }
            spec.extra_args = items[0..n];
        }
    }
    return spec;
}

fn numField(obj: std.json.ObjectMap, key: []const u8, dflt: usize) usize {
    const v = obj.get(key) orelse return dflt;
    return switch (v) {
        .integer => |n| if (n > 0) @intCast(n) else dflt,
        .float => |f| if (f > 0) @intFromFloat(f) else dflt,
        else => dflt,
    };
}

fn numFloatField(obj: std.json.ObjectMap, key: []const u8, dflt: f64) f64 {
    const v = obj.get(key) orelse return dflt;
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => dflt,
    };
}

fn handleAgentRpc(allocator: std.mem.Allocator, fd: c_int) !void {
    defer _ = c.close(fd);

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
    const path = it.next() orelse return;

    if (std.mem.eql(u8, method, "GET")) {
        if (std.mem.startsWith(u8, path, "/agent/v1/health")) {
            // 诚实上报：cpu_cores 取实际值，不再硬编码
            const cores = std.Thread.getCpuCount() catch 0;
            var buf: [256]u8 = undefined;
            const fallback = "{\"status\":\"HEALTHY\",\"role\":\"LOAD_GENERATOR\"}";
            const json = std.fmt.bufPrint(&buf, "{{\"status\":\"HEALTHY\",\"role\":\"LOAD_GENERATOR\",\"cpu_cores\":{d},\"port\":{d}}}", .{ cores, global_agent_state.port }) catch fallback;
            return sendAgentJson(fd, 200, json);
        } else if (std.mem.startsWith(u8, path, "/agent/v1/task/status")) {
            global_agent_state.acquire();
            defer global_agent_state.release();

            // 已完成任务把子进程的完整 JSON 报告一并回传：分布式聚合需要
            // latency_buckets/latency_stats 才能算出真实分位。
            const resp_json = if (global_agent_state.report_len > 0)
                try std.fmt.allocPrint(allocator, "{{\"status\":\"{s}\",\"running\":{any},\"qps\":{d:.1},\"p50_ms\":{d:.2},\"p99_ms\":{d:.2},\"errors\":{d},\"report\":{s}}}", .{
                    @tagName(global_agent_state.status),
                    global_agent_state.running,
                    global_agent_state.qps,
                    global_agent_state.p50_ms,
                    global_agent_state.p99_ms,
                    global_agent_state.errors,
                    global_agent_state.report_buf[0..global_agent_state.report_len],
                })
            else
                try std.fmt.allocPrint(allocator, "{{\"status\":\"{s}\",\"running\":{any},\"qps\":{d:.1},\"p50_ms\":{d:.2},\"p99_ms\":{d:.2},\"errors\":{d}}}", .{
                    @tagName(global_agent_state.status),
                    global_agent_state.running,
                    global_agent_state.qps,
                    global_agent_state.p50_ms,
                    global_agent_state.p99_ms,
                    global_agent_state.errors,
                });
            defer allocator.free(resp_json);
            return sendAgentJson(fd, 200, resp_json);
        }
    } else if (std.mem.eql(u8, method, "POST")) {
        // P3-16: 鉴权检查——如果配置了 API Token，验证 Authorization 头
        if (global_agent_state.api_token != null) {
            const expected = global_agent_state.api_token.?;
            const auth_header = "Authorization: Bearer ";
            if (std.mem.indexOf(u8, req, auth_header)) |ah_idx| {
                const tok_start = ah_idx + auth_header.len;
                const tok_end = std.mem.indexOfScalar(u8, req[tok_start..], '\r') orelse tok_start;
                const provided = req[tok_start .. tok_start + @min(tok_end, req.len - tok_start)];
                if (!security.tokenEquals(expected, provided)) {
                    return sendAgentJson(fd, 401, "{\"status\":\"error\",\"message\":\"invalid api token\"}");
                }
            } else {
                return sendAgentJson(fd, 401, "{\"status\":\"error\",\"message\":\"missing authorization header\"}");
            }
        }

        if (std.mem.startsWith(u8, path, "/agent/v1/task/dispatch")) {
            return handleDispatch(allocator, fd, req);
        } else if (std.mem.startsWith(u8, path, "/agent/v1/task/stop")) {
            g_stop_requested.store(true, .release);
            global_agent_state.acquire();
            global_agent_state.running = false;
            global_agent_state.status = .COMPLETED;
            global_agent_state.release();

            const resp = "{\"status\":\"STOPPED\",\"message\":\"Task halt requested\"}";
            return sendAgentJson(fd, 200, resp);
        }
    }

    const not_found = "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n\r\nNot Found";
    _ = c.send(fd, not_found.ptr, not_found.len, 0);
}

fn handleDispatch(allocator: std.mem.Allocator, fd: c_int, req: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const spec = parseTaskSpec(arena.allocator(), req) orelse {
        return sendAgentJson(fd, 400, "{\"status\":\"error\",\"message\":\"invalid task spec (need JSON body with target_url)\"}");
    };

    // b5f: 派发目标同样过白名单 + 元数据地址拦截（agent 可能部署在云上，SSRF 后果更严重）
    switch (security.checkTarget(spec.target_url, security.envAllowlist())) {
        .allowed => {},
        else => |bad| {
            var ebuf: [256]u8 = undefined;
            const emsg = std.fmt.bufPrint(&ebuf, "{{\"status\":\"error\",\"message\":\"target rejected: {s}\"}}", .{security.verdictName(bad)}) catch
                "{\"status\":\"error\",\"message\":\"target rejected\"}";
            return sendAgentJson(fd, 400, emsg);
        },
    }

    // 单任务并发闸门：已有任务在跑则拒绝
    global_agent_state.acquire();
    if (global_agent_state.running) {
        global_agent_state.release();
        return sendAgentJson(fd, 429, "{\"status\":\"error\",\"message\":\"a task is already running\"}");
    }
    global_agent_state.status = .SCHEDULED;
    global_agent_state.running = true;
    global_agent_state.t0_timestamp_ns = spec.t0_ns;
    global_agent_state.concurrency = spec.concurrency;
    global_agent_state.duration_s = spec.duration_s;
    // 派发即重置指标，避免读到上一任务的残值（诚实：RUNNING 期 qps 归零直到完成回填）
    global_agent_state.qps = 0.0;
    global_agent_state.p50_ms = 0.0;
    global_agent_state.p99_ms = 0.0;
    global_agent_state.errors = 0;
    global_agent_state.report_len = 0;
    global_agent_state.release();
    g_stop_requested.store(false, .release);

    // 复制到长生命周期堆，交给后台线程（arena 会在本帧返回后失效）
    const owned_url = allocator.dupe(u8, spec.target_url) catch return sendAgentJson(fd, 500, "{\"status\":\"error\",\"message\":\"oom\"}");
    const owned_proto = allocator.dupe(u8, spec.proto) catch {
        allocator.free(owned_url);
        return sendAgentJson(fd, 500, "{\"status\":\"error\",\"message\":\"oom\"}");
    };

    // extra_args 来自 arena（本帧结束即失效），必须复制到长生命周期堆
    var owned_spec = spec;
    var owned_extra: []const []const u8 = &.{};
    if (spec.extra_args.len > 0) {
        const args = allocator.alloc([]const u8, spec.extra_args.len) catch {
            allocator.free(owned_url);
            allocator.free(owned_proto);
            return sendAgentJson(fd, 500, "{\"status\":\"error\",\"message\":\"oom\"}");
        };
        var copied: usize = 0;
        while (copied < spec.extra_args.len) : (copied += 1) {
            args[copied] = allocator.dupe(u8, spec.extra_args[copied]) catch {
                for (args[0..copied]) |a| allocator.free(a);
                allocator.free(args);
                allocator.free(owned_url);
                allocator.free(owned_proto);
                return sendAgentJson(fd, 500, "{\"status\":\"error\",\"message\":\"oom\"}");
            };
        }
        owned_extra = args;
    }
    owned_spec.extra_args = owned_extra;

    _ = std.Thread.spawn(.{}, runAgentTaskThread, .{ allocator, owned_url, owned_proto, owned_spec }) catch {
        for (owned_extra) |a| allocator.free(a);
        if (owned_extra.len > 0) allocator.free(owned_extra);
        allocator.free(owned_url);
        allocator.free(owned_proto);
        global_agent_state.acquire();
        global_agent_state.running = false;
        global_agent_state.status = .FAILED;
        global_agent_state.release();
        return sendAgentJson(fd, 500, "{\"status\":\"error\",\"message\":\"failed to spawn task thread\"}");
    };

    // 202 Accepted：任务已调度（等待 T0 栅栏后真实执行），绝不伪造完成指标
    return sendAgentJson(fd, 202, "{\"status\":\"ACCEPTED\",\"state\":\"SCHEDULED\",\"message\":\"task scheduled; await T0 barrier then run real benchmark (poll /agent/v1/task/status)\"}");
}

/// 后台线程：等待 T0 纳秒栅栏 -> 以自身二进制跑真实压测子进程 -> 解析真指标回填
fn runAgentTaskThread(allocator: std.mem.Allocator, url: []const u8, proto: []const u8, spec: TaskSpec) void {
    defer allocator.free(url);
    defer allocator.free(proto);
    defer {
        for (spec.extra_args) |a| allocator.free(a);
        if (spec.extra_args.len > 0) allocator.free(spec.extra_args);
    }

    // T0 栅栏：sleep-until（带上限保护，t0 过远视为配置错误直接放弃）。
    // 必须用墙钟：t0_ns 由编排节点下发，CLOCK_MONOTONIC 的基准跨机器不可比。
    if (spec.t0_ns > 0) {
        const now = time.wallNs();
        if (spec.t0_ns > now) {
            const delta = spec.t0_ns - now;
            const max_wait_ns: u64 = 60_000_000_000; // 60s 上限
            if (delta > max_wait_ns) {
                markFailed(allocator);
                return;
            }
            var remaining = delta;
            while (remaining > 0 and !g_stop_requested.load(.acquire)) {
                const step = @min(remaining, 20_000_000); // 20ms 粒度以便响应 stop
                time.sleepNs(step);
                remaining -= step;
            }
            if (g_stop_requested.load(.acquire)) {
                markStopped();
                return;
            }
        }
    }

    global_agent_state.acquire();
    global_agent_state.status = .RUNNING;
    global_agent_state.release();

    const self_exe = selfExePath(allocator) catch {
        markFailed(allocator);
        return;
    };
    defer allocator.free(self_exe);

    var argv_buf: [64][]const u8 = undefined;
    var i: usize = 0;
    argv_buf[i] = self_exe;
    i += 1;
    argv_buf[i] = "run";
    i += 1;
    argv_buf[i] = url;
    i += 1;

    var c_buf: [32]u8 = undefined;
    var t_buf: [32]u8 = undefined;
    var d_buf: [32]u8 = undefined;
    var s_buf: [32]u8 = undefined;
    var p_buf: [16]u8 = undefined;
    const c_str = std.fmt.bufPrint(&c_buf, "{d}", .{spec.concurrency}) catch "1000";
    const threads = if (spec.threads > 0) spec.threads else @max(1, @min(spec.concurrency, 8));
    const t_str = std.fmt.bufPrint(&t_buf, "{d}", .{threads}) catch "1";
    const d_str = std.fmt.bufPrint(&d_buf, "{d:.1}", .{spec.duration_s}) catch "10.0";
    const s_str = std.fmt.bufPrint(&s_buf, "{d}", .{spec.streams}) catch "1";

    argv_buf[i] = "-c";
    i += 1;
    argv_buf[i] = c_str;
    i += 1;
    argv_buf[i] = "-t";
    i += 1;
    argv_buf[i] = t_str;
    i += 1;
    argv_buf[i] = "-d";
    i += 1;
    argv_buf[i] = d_str;
    i += 1;
    argv_buf[i] = "-s";
    i += 1;
    argv_buf[i] = s_str;
    i += 1;
    if (proto.len > 0) {
        const p_str = std.fmt.bufPrint(&p_buf, "-p{s}", .{proto}) catch "-p";
        // -p 需拆成两个 argv：这里直接构 "-p" 与 proto 两个 token
        argv_buf[i] = "-p";
        i += 1;
        argv_buf[i] = proto;
        i += 1;
        _ = p_str;
    }
    if (i + spec.extra_args.len + 1 > argv_buf.len) {
        markFailed(allocator);
        return;
    }
    for (spec.extra_args) |a| {
        argv_buf[i] = a;
        i += 1;
    }
    argv_buf[i] = "--json";
    i += 1;

    const argv = argv_buf[0..i];

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const result = std.process.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    }) catch {
        markFailed(allocator);
        return;
    };
    defer allocator.free(result.stdout);
    defer if (result.stderr.len > 0) allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) {
            markFailed(allocator);
            return;
        },
        else => {
            markFailed(allocator);
            return;
        },
    }

    // 解析真实 JSON 指标
    const json_start = std.mem.indexOfScalar(u8, result.stdout, '{') orelse {
        markFailed(allocator);
        return;
    };
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, result.stdout[json_start..], .{}) catch {
        markFailed(allocator);
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        markFailed(allocator);
        return;
    }
    const root = parsed.value.object;

    const qps = numFloatField(root, "qps", 0.0);
    var p50: f64 = 0.0;
    var p99: f64 = 0.0;
    if (root.get("latency_ms")) |lat| if (lat == .object) {
        p50 = numFloatField(lat.object, "p50", 0.0);
        p99 = numFloatField(lat.object, "p99", 0.0);
    };
    const err_total = numField(root, "requests_failed", 0) +
        numField(root, "errors_connect", 0) +
        numField(root, "errors_timeout", 0);

    global_agent_state.acquire();
    global_agent_state.running = false;
    global_agent_state.status = .COMPLETED;
    global_agent_state.qps = qps;
    global_agent_state.p50_ms = p50;
    global_agent_state.p99_ms = p99;
    global_agent_state.errors = err_total;
    global_agent_state.report_len = blk: {
        const json_end = std.mem.lastIndexOfScalar(u8, result.stdout, '}') orelse break :blk 0;
        if (json_end < json_start) break :blk 0;
        const report = result.stdout[json_start .. json_end + 1];
        const n = @min(report.len, global_agent_state.report_buf.len);
        @memcpy(global_agent_state.report_buf[0..n], report[0..n]);
        break :blk n;
    };
    global_agent_state.release();
}

fn markFailed(allocator: std.mem.Allocator) void {
    _ = allocator;
    global_agent_state.acquire();
    global_agent_state.running = false;
    global_agent_state.status = .FAILED;
    global_agent_state.release();
}

fn markStopped() void {
    global_agent_state.acquire();
    global_agent_state.running = false;
    global_agent_state.status = .COMPLETED;
    global_agent_state.release();
}

fn sendAgentJson(fd: c_int, code: u16, json: []const u8) !void {
    var hdr_buf: [256]u8 = undefined;
    const status_text = switch (code) {
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        429 => "Too Many Requests",
        else => "Internal Server Error",
    };
    const hdr = try std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ code, status_text, json.len });
    _ = c.send(fd, hdr.ptr, hdr.len, 0);
    _ = c.send(fd, json.ptr, json.len, 0);
}

/// 通过 /proc/self/exe 读取自身可执行路径（Linux），用于以子进程方式复用完整 run 引擎
fn selfExePath(allocator: std.mem.Allocator) ![]u8 {
    var buf: [4096]u8 = undefined;
    const n = c.readlink("/proc/self/exe", &buf, buf.len);
    if (n <= 0) return error.PathUnavailable;
    return allocator.dupe(u8, buf[0..@intCast(n)]);
}

test "agent parseTaskSpec requires target_url and reads numerics" {
    const gpa = std.testing.allocator;
    const req = "POST /agent/v1/task/dispatch HTTP/1.1\r\n\r\n{\"target_url\":\"http://10.0.0.1:8080/\",\"concurrency\":2000,\"duration_s\":5.5,\"t0_ns\":123456}";
    const spec = parseTaskSpec(gpa, req).?;
    defer gpa.free(spec.target_url);
    try std.testing.expectEqualStrings("http://10.0.0.1:8080/", spec.target_url);
    try std.testing.expectEqual(@as(usize, 2000), spec.concurrency);
    try std.testing.expectEqual(@as(f64, 5.5), spec.duration_s);
    try std.testing.expectEqual(@as(u64, 123456), spec.t0_ns);

    // 缺 url 必须 fail-closed 返回 null
    try std.testing.expect(parseTaskSpec(gpa, "GET /x\r\n\r\n{\"concurrency\":10}") == null);
    // 非法 JSON 必须 fail-closed 返回 null
    try std.testing.expect(parseTaskSpec(gpa, "GET /x\r\n\r\nnot-json") == null);
}
