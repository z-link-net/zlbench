const std = @import("std");
const build_options = @import("build_options");
const http_request = @import("../proto/http_request.zig");
const signals = @import("../signals.zig");
const time = @import("../stats/time.zig");
const cli = @import("../cli.zig");
const metrics_mod = @import("../stats/metrics.zig");
const security = @import("../security/guard.zig");
const swallowed = @import("../swallowed.zig");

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

/// 单进程任务槽上限（评审 P2-10：agent 并发任务数可配）。
/// 再往上瓶颈已在 CPU / 网卡队列而不是槽位，16 足够覆盖一机多 IP 多队列的发压场景。
pub const MAX_TASK_SLOTS: usize = 16;

/// 一个任务槽 = 一次 dispatch 的全部可变状态。
/// 旧实现把这些字段平铺在 AgentState 上，等价于"永远只有 1 个槽"：
/// 第二个任务只能吃 429，且停止标志是全局 bool，停 A 会连带杀掉 B。
pub const TaskSlot = struct {
    /// 任务 id（0 表示槽从未使用）；task/stop 与 status 用 ?task=<id> 定位
    id: u64 = 0,
    status: AgentTaskStatus = .IDLE,
    running: bool = false,
    t0_timestamp_ns: u64 = 0,
    concurrency: usize = 0,
    duration_s: f64 = 0,
    qps: f64 = 0.0,
    /// 本任务的完整 run JSON 报告（含 latency_buckets / latency_stats）。
    /// 只回传 p50/p99 会让编排侧退化到"4 点重建分布"，分位必然失真。
    /// 堆 dupe、无固定上限（评审 P1-4：旧 16KB 静态缓冲静默截断大报告，
    /// 编排侧拿到残缺 JSON 整场误判 FAIL）。所有权归 c_allocator，
    /// 覆盖/重置时释放；一律在 agent 锁保护下读写。
    report_buf: []u8 = &.{},
    p50_ms: f64 = 0.0,
    p99_ms: f64 = 0.0,
    errors: u64 = 0,
    /// 本槽停止哨兵（写：task/stop；读：T0 等待循环）。
    /// 必须按槽独立，否则全局标志会让"停一个"变成"停全部"。
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// 任务线程是否尚未收尾。task/stop 会立刻把 running 标 false（编排侧轮询要
    /// 尽快看到终态），但槽在此时仍属旧线程——线程写完终态前不得把槽分给新任务，
    /// 否则旧线程回填会污染新任务的数据。
    thread_alive: bool = false,
};

pub const AgentState = struct {
    port: u16 = 9091,
    // P3-16: Agent 鉴权 Token
    api_token: ?[]const u8 = null,
    /// 允许同时承载的任务数（评审 P2-10）。1 = 旧单任务语义：第二个 dispatch
    /// 直接 429，且无 id 轮询看到的仍是同一个槽，编排侧行为完全不变。
    max_tasks: usize = 1,
    slots: [MAX_TASK_SLOTS]TaskSlot = std.mem.zeroes([MAX_TASK_SLOTS]TaskSlot),
    /// 最近一次分配/读取的槽下标：不带 task id 的 status 轮询读它，
    /// 保住 cluster.zig「GET /agent/v1/task/status」的既有契约。
    last_slot: usize = 0,
    next_id: u64 = 1,
    lock: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn acquire(self: *AgentState) void {
        while (self.lock.swap(true, .acquire)) {
            std.atomic.spinLoopHint();
        }
    }
    pub fn release(self: *AgentState) void {
        self.lock.store(false, .release);
    }

    /// 持锁调用：占用中的槽数（运行中，或终态已标但线程尚未收尾）
    pub fn busyCountLocked(self: *AgentState) usize {
        var n: usize = 0;
        for (&self.slots) |*s| {
            if (s.running or s.thread_alive) n += 1;
        }
        return n;
    }

    /// 持锁调用：分配一个可用槽并返回下标；已达 max_tasks 返回 null。
    /// 优先从未使用（id==0）的槽，全用完时复用最旧的终态槽。
    pub fn allocSlotLocked(self: *AgentState) ?usize {
        if (self.busyCountLocked() >= self.max_tasks) return null;
        for (&self.slots, 0..) |*s, idx| {
            if (s.id == 0 and !s.running and !s.thread_alive) {
                self.last_slot = idx;
                return idx;
            }
        }
        var best: ?usize = null;
        for (&self.slots, 0..) |*s, idx| {
            if (s.running or s.thread_alive) continue;
            if (best == null or s.id < self.slots[best.?].id) best = idx;
        }
        if (best) |b| self.last_slot = b;
        return best;
    }

    /// 持锁调用：按 task id 定位槽（id==0 是"从未使用"，不参与匹配）
    pub fn findSlotLocked(self: *AgentState, id: u64) ?*TaskSlot {
        if (id == 0) return null;
        for (&self.slots) |*s| {
            if (s.id == id) return s;
        }
        return null;
    }

    /// 持锁调用：无 task id 查询时的默认槽（等价旧单槽语义）
    pub fn primarySlotLocked(self: *AgentState) *TaskSlot {
        return &self.slots[self.last_slot];
    }
};

pub var global_agent_state = AgentState{};

/// agent 并发额度取值口径：CLI 显式值 > ZLBENCH_AGENT_MAX_TASKS > 1。
/// 越界一律 clamp 到 [1, MAX_TASK_SLOTS]——不能让 0 悄悄变成"永远拒绝"，
/// 也不能让 64 悄悄变成"槽位无限"。
pub fn resolveMaxTasks(cli_value: usize) usize {
    var n = cli_value;
    if (n <= 1) {
        if (c.getenv("ZLBENCH_AGENT_MAX_TASKS")) |ptr| {
            const v = std.mem.span(ptr);
            if (v.len > 0) n = std.fmt.parseInt(usize, v, 10) catch n;
        }
    }
    return @min(@max(n, 1), MAX_TASK_SLOTS);
}

/// 启动常驻轻量 Daemon Agent（监听端口，提供 RPC 控制面）
pub fn startAgentDaemon(allocator: std.mem.Allocator, bind_ip: []const u8, port: u16, max_tasks: usize) !void {
    global_agent_state.port = port;
    // 评审 P2-10：并发任务数可配（CLI 显式值优先，其次 env，最终 clamp）
    global_agent_state.max_tasks = resolveMaxTasks(max_tasks);
    std.debug.print("Agent Capacity:     [OK] max concurrent tasks = {d} (slots {d})\n", .{ global_agent_state.max_tasks, MAX_TASK_SLOTS });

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
        if (signals.requested()) {
            const drain = drainRunningSlots();
            if (drain.inflight == 0) {
                std.debug.print("Agent: 收到终止信号，关闭 RPC 监听并退出\n", .{});
            } else {
                std.debug.print("Agent: 收到终止信号，已通知 {d} 个在跑任务收尾（未排空 {d} 个），关闭 RPC 监听并退出\n", .{ drain.inflight, drain.leftover });
            }
            break;
        }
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

        handleAgentRpc(allocator, client_fd) catch { swallowed.note(.agent_rpc); };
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

    var req_buf: [32768]u8 = undefined;
    const req = http_request.readRequest(fd, &req_buf) catch return;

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
            // 带 ?task=<id> 定位具体槽；不带 id 时读"最近一次分配的槽"。
            // cluster.zig 的轮询正是不带 id 的形态，max_tasks=1 下与旧单槽输出等价。
            // 已完成任务把子进程的完整 JSON 报告一并回传：分布式聚合需要
            // latency_buckets/latency_stats 才能算出真实分位。
            global_agent_state.acquire();
            defer global_agent_state.release();
            const cur = blk: {
                break :blk if (parseTaskIdParam(path)) |id|
                    global_agent_state.findSlotLocked(id) orelse global_agent_state.primarySlotLocked()
                else
                    global_agent_state.primarySlotLocked();
            };
            var report_field: ?[]u8 = null;
            defer if (report_field) |rf| allocator.free(rf);
            if (cur.report_buf.len > 0) {
                report_field = try std.fmt.allocPrint(allocator, ",\"report\":{s}", .{cur.report_buf});
            }
            const tasks_json = try renderTaskList(allocator);
            defer allocator.free(tasks_json);
            const resp_json = try std.fmt.allocPrint(allocator, "{{\"status\":\"{s}\",\"running\":{any},\"qps\":{d:.1},\"p50_ms\":{d:.2},\"p99_ms\":{d:.2},\"errors\":{d},\"git_sha\":\"{s}\",\"task_id\":{d},\"max_tasks\":{d},\"busy_tasks\":{d},\"tasks\":{s}{s}}}", .{
                @tagName(cur.status),
                cur.running,
                cur.qps,
                cur.p50_ms,
                cur.p99_ms,
                cur.errors,
                build_options.git_sha,
                cur.id,
                global_agent_state.max_tasks,
                global_agent_state.busyCountLocked(),
                tasks_json,
                if (report_field) |rf| rf else "",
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
            // 带 ?task=<id> 只停那一个槽；不带 id 停全部占用中的槽。
            // 旧实现是全局 bool，多任务下停 A 会连带杀掉 B（评审 P2-10）。
            const want_id = parseTaskIdParam(path);
            global_agent_state.acquire();
            var stopped: usize = 0;
            if (want_id) |id| {
                if (global_agent_state.findSlotLocked(id)) |sl| {
                    requestStopLocked(sl);
                    stopped += 1;
                }
            } else {
                for (&global_agent_state.slots) |*sl| {
                    if (sl.running or sl.thread_alive) {
                        requestStopLocked(sl);
                        stopped += 1;
                    }
                }
            }
            const busy_after = global_agent_state.busyCountLocked();
            global_agent_state.release();

            var sbuf: [128]u8 = undefined;
            const resp = std.fmt.bufPrint(&sbuf, "{{\"status\":\"STOPPED\",\"stopped_tasks\":{d},\"busy_tasks\":{d}}}", .{ stopped, busy_after }) catch
                "{\"status\":\"STOPPED\",\"message\":\"Task halt requested\"}";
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

    // 并发闸门：占用槽达到 max_tasks 才拒绝（评审 P2-10：旧实现写死"只能 1 个"）
    global_agent_state.acquire();
    const slot_idx = global_agent_state.allocSlotLocked();
    if (slot_idx == null) {
        const busy = global_agent_state.busyCountLocked();
        const limit = global_agent_state.max_tasks;
        global_agent_state.release();
        var gbuf: [192]u8 = undefined;
        const gmsg = std.fmt.bufPrint(&gbuf, "{{\"status\":\"error\",\"message\":\"agent concurrency limit reached\",\"busy_tasks\":{d},\"max_tasks\":{d}}}", .{ busy, limit }) catch
            "{\"status\":\"error\",\"message\":\"a task is already running\"}";
        return sendAgentJson(fd, 429, gmsg);
    }
    const slot = &global_agent_state.slots[slot_idx.?];
    resetSlotLocked(slot, global_agent_state.next_id);
    global_agent_state.next_id += 1;
    slot.status = .SCHEDULED;
    slot.running = true;
    slot.thread_alive = true; // 槽在新线程收尾前不得再次分配
    slot.t0_timestamp_ns = spec.t0_ns;
    slot.concurrency = spec.concurrency;
    slot.duration_s = spec.duration_s;
    global_agent_state.release();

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

    _ = std.Thread.spawn(.{}, runAgentTaskThread, .{ allocator, owned_url, owned_proto, owned_spec, slot }) catch {
        for (owned_extra) |a| allocator.free(a);
        if (owned_extra.len > 0) allocator.free(owned_extra);
        allocator.free(owned_url);
        allocator.free(owned_proto);
        global_agent_state.acquire();
        slot.running = false;
        slot.thread_alive = false;
        slot.status = .FAILED;
        global_agent_state.release();
        return sendAgentJson(fd, 500, "{\"status\":\"error\",\"message\":\"failed to spawn task thread\"}");
    };

    // 202 Accepted：任务已调度（等待 T0 栅栏后真实执行），绝不伪造完成指标。
    // 回带 task_id：多任务并发时调用方要靠它区分 stop/status 的目标槽。
    var rbuf: [256]u8 = undefined;
    const r202 = std.fmt.bufPrint(&rbuf, "{{\"status\":\"ACCEPTED\",\"state\":\"SCHEDULED\",\"task_id\":{d},\"message\":\"task scheduled; await T0 barrier then run real benchmark (poll /agent/v1/task/status?task={d})\"}}", .{ slot.id, slot.id }) catch
        "{\"status\":\"ACCEPTED\",\"state\":\"SCHEDULED\"}";
    return sendAgentJson(fd, 202, r202);
}

/// 后台线程：等待 T0 纳秒栅栏 -> 以自身二进制跑真实压测子进程 -> 解析真指标回填
fn runAgentTaskThread(allocator: std.mem.Allocator, url: []const u8, proto: []const u8, spec: TaskSpec, slot: *TaskSlot) void {
    defer allocator.free(url);
    defer allocator.free(proto);
    defer {
        for (spec.extra_args) |a| allocator.free(a);
        if (spec.extra_args.len > 0) allocator.free(spec.extra_args);
    }
    // 放最外层 defer：任何早退路径都要释放槽占用标记，否则槽会被永久挂住
    // （allocSlotLocked 视 thread_alive 为占用，以保证不串槽回填）。
    defer {
        global_agent_state.acquire();
        slot.thread_alive = false;
        global_agent_state.release();
    }

    // T0 栅栏：sleep-until（带上限保护，t0 过远视为配置错误直接放弃）。
    // 必须用墙钟：t0_ns 由编排节点下发，CLOCK_MONOTONIC 的基准跨机器不可比。
    if (spec.t0_ns > 0) {
        const now = time.wallNs();
        if (spec.t0_ns > now) {
            const delta = spec.t0_ns - now;
            const max_wait_ns: u64 = 60_000_000_000; // 60s 上限
            if (delta > max_wait_ns) {
                markFailed(slot);
                return;
            }
            var remaining = delta;
            while (remaining > 0 and !slot.stop_requested.load(.acquire)) {
                const step = @min(remaining, 20_000_000); // 20ms 粒度以便响应 stop
                time.sleepNs(step);
                remaining -= step;
            }
            if (slot.stop_requested.load(.acquire)) {
                markStopped(slot);
                return;
            }
        }
    }

    global_agent_state.acquire();
    slot.status = .RUNNING;
    global_agent_state.release();

    const self_exe = selfExePath(allocator) catch {
        markFailed(slot);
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
        markFailed(slot);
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
        markFailed(slot);
        return;
    };
    defer allocator.free(result.stdout);
    defer if (result.stderr.len > 0) allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) {
            markFailed(slot);
            return;
        },
        else => {
            markFailed(slot);
            return;
        },
    }

    // 解析真实 JSON 指标
    const json_start = std.mem.indexOfScalar(u8, result.stdout, '{') orelse {
        markFailed(slot);
        return;
    };
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, result.stdout[json_start..], .{}) catch {
        markFailed(slot);
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        markFailed(slot);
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
    slot.running = false;
    slot.status = .COMPLETED;
    slot.qps = qps;
    slot.p50_ms = p50;
    slot.p99_ms = p99;
    slot.errors = err_total;
    const report_slice = blk: {
        const json_end = std.mem.lastIndexOfScalar(u8, result.stdout, '}') orelse break :blk @as([]const u8, "");
        if (json_end < json_start) break :blk @as([]const u8, "");
        break :blk result.stdout[json_start .. json_end + 1];
    };
    storeReportLocked(slot, report_slice);
    global_agent_state.release();
}

/// 覆盖式保存/释放上一任务报告（须持 acquire 锁）。
/// 超过 4MB 视为异常按无报告处理——诚实置空，让编排侧 fail-closed，而不是截断后硬解析。
fn storeReportLocked(slot: *TaskSlot, report: []const u8) void {
    if (slot.report_buf.len > 0) {
        std.c.free(slot.report_buf.ptr);
        slot.report_buf = &.{};
    }
    if (report.len == 0 or report.len > 4 * 1024 * 1024) return;
    slot.report_buf = std.heap.c_allocator.dupe(u8, report) catch return;
}

fn markFailed(slot: *TaskSlot) void {
    global_agent_state.acquire();
    slot.running = false;
    slot.status = .FAILED;
    global_agent_state.release();
}

fn markStopped(slot: *TaskSlot) void {
    global_agent_state.acquire();
    slot.running = false;
    slot.status = .COMPLETED;
    global_agent_state.release();
}

/// 置停止位并立刻落终态（须持锁）：编排侧轮询要尽快看到非 RUNNING，
/// 但槽本身要等线程自己把 thread_alive 清掉才可复用。
fn requestStopLocked(slot: *TaskSlot) void {
    slot.stop_requested.store(true, .release);
    if (slot.running) {
        slot.running = false;
        slot.status = .COMPLETED;
    }
}

/// 停机排空结果：inflight = 收到停止标记的运行中任务数，leftover = 排空窗口耗尽
/// 后仍未收尾的槽数（进程退出会腰斩它们，日志里必须留痕，否则事后无从判断丢了几条）。
const ShutdownDrain = struct { inflight: usize = 0, leftover: usize = 0 };

/// 排空预算：够 engine 侧在 tick 点落终态并写完报表，又不至于拖住 systemd 停机。
const SHUTDOWN_DRAIN_BUDGET_NS: u64 = 5_000_000_000;
const SHUTDOWN_DRAIN_STEP_NS: u64 = 100_000_000;

/// SIGTERM/SIGINT 停机排空（评审 P2-11）：单元里 KillSignal=SIGTERM 后，旧行为是
/// accept 循环一 break 进程就退，在跑任务的 worker 线程被腰斩 —— 编排侧只看到连接被拒，
/// 部分报表一并丢失。这里先给每个运行中槽位打停止标记（线程在 tick 点收尾并落终态），
/// 再等一个有界窗口；超时就照常退出，绝不让停机动不动卡满 TimeoutStopSec。
fn drainRunningSlots() ShutdownDrain {
    var st = &global_agent_state;
    st.acquire();
    var inflight: usize = 0;
    for (&st.slots) |*slot| {
        if (slot.running) {
            requestStopLocked(slot);
            inflight += 1;
        }
    }
    st.release();

    var res = ShutdownDrain{ .inflight = inflight };
    if (inflight == 0) return res;
    var waited: u64 = 0;
    while (waited < SHUTDOWN_DRAIN_BUDGET_NS) : (waited += SHUTDOWN_DRAIN_STEP_NS) {
        st.acquire();
        const busy = st.busyCountLocked();
        st.release();
        if (busy == 0) break;
        time.sleepNs(SHUTDOWN_DRAIN_STEP_NS);
    }
    st.acquire();
    res.leftover = st.busyCountLocked();
    st.release();
    return res;
}

/// 承载新任务前整体重置槽（须持锁）。复用的槽可能还挂着上一任务的报告与指标，
/// 不重置就会让编排侧读到串槽数据。
fn resetSlotLocked(slot: *TaskSlot, id: u64) void {
    if (slot.report_buf.len > 0) std.c.free(slot.report_buf.ptr);
    slot.* = .{ .id = id };
}

/// 从请求路径解析 ?task=<id>；无 query 或非法 → null（走默认槽，保持旧契约）
fn parseTaskIdParam(path: []const u8) ?u64 {
    const q = std.mem.indexOfScalar(u8, path, '?') orelse return null;
    var it = std.mem.splitScalar(u8, path[q + 1 ..], '&');
    const key = "task=";
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv, key)) {
            return std.fmt.parseInt(u64, kv[key.len..], 10) catch null;
        }
    }
    return null;
}

/// 列出全部已使用槽的摘要，供多任务观测。旧解析只读顶层字段，多出来的键被忽略，
/// 因此加这个字段不会破坏 cluster.zig 的兼容。
fn renderTaskList(allocator: std.mem.Allocator) ![]u8 {
    var list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer list.deinit(allocator);
    try list.appendSlice(allocator, "[");
    for (&global_agent_state.slots) |*sl| {
        if (sl.id == 0) continue;
        if (list.items.len > 1) try list.appendSlice(allocator, ",");
        try list.print(allocator, "{{\"task_id\":{d},\"status\":\"{s}\",\"running\":{any},\"qps\":{d:.1},\"p50_ms\":{d:.2},\"p99_ms\":{d:.2},\"errors\":{d}}}", .{
            sl.id,
            @tagName(sl.status),
            sl.running,
            sl.qps,
            sl.p50_ms,
            sl.p99_ms,
            sl.errors,
        });
    }
    try list.appendSlice(allocator, "]");
    return list.toOwnedSlice(allocator);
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

test "agent: agent parseTaskSpec requires target_url and reads numerics" {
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

test "agent: parseTaskSpec passes extra_args through and skips non-strings" {
    // 生产路径同样用 arena 解析（handleDispatch），这里保持同一所有权口径
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const req = "POST /agent/v1/task/dispatch HTTP/1.1\r\n\r\n{\"target_url\":\"http://10.0.0.1:8080/\",\"extra_args\":[\"--method\",\"POST\",\"--header\",\"X-A:1\",7,\"--rate\",1000]}";
    const spec = parseTaskSpec(gpa, req).?;
    defer gpa.free(spec.target_url);
    // 白名单外参数只能靠透传保住：漏掉任何一个都会让分布式参数在发压机上静默失效
    try std.testing.expectEqual(@as(usize, 5), spec.extra_args.len);
    try std.testing.expectEqualStrings("--method", spec.extra_args[0]);
    try std.testing.expectEqualStrings("X-A:1", spec.extra_args[3]);
    try std.testing.expectEqualStrings("--rate", spec.extra_args[4]);

    // 0/负数一律回落默认值（不能让 --concurrency 0 变成远端 0 连接空跑）
    const zero = parseTaskSpec(gpa, "POST /x HTTP/1.1\r\n\r\n{\"target_url\":\"http://h/\",\"concurrency\":0}").?;
    defer gpa.free(zero.target_url);
    try std.testing.expectEqual(@as(usize, 1000), zero.concurrency);

    // extra_args 非数组不得污染透传列表
    const bad = parseTaskSpec(gpa, "POST /x HTTP/1.1\r\n\r\n{\"target_url\":\"http://h/\",\"extra_args\":\"--rate 1\"}").?;
    defer gpa.free(bad.target_url);
    try std.testing.expectEqual(@as(usize, 0), bad.extra_args.len);
}

test "agent: storeReportLocked owns slot heap memory and drops oversized reports honestly" {
    const st = &global_agent_state;
    st.acquire();
    defer st.release();
    var slot = TaskSlot{};

    storeReportLocked(&slot, "{\"a\":1}");
    try std.testing.expectEqualStrings("{\"a\":1}", slot.report_buf);

    // 覆盖写：旧缓冲必须释放（否则 48h 随机 soak 会按任务数线性漏内存）
    storeReportLocked(&slot, "{\"b\":2}");
    try std.testing.expectEqualStrings("{\"b\":2}", slot.report_buf);

    // 空报告 → 置空（编排侧按"无报告"fail-closed，而不是保留上一任务的陈旧报告）
    storeReportLocked(&slot, "");
    try std.testing.expectEqual(@as(usize, 0), slot.report_buf.len);

    // 超过 4MB → 诚实置空，绝不截断后硬解析
    const huge = try std.heap.c_allocator.alloc(u8, 4 * 1024 * 1024 + 1);
    defer std.heap.c_allocator.free(huge);
    @memset(huge, 'x');
    storeReportLocked(&slot, huge);
    try std.testing.expectEqual(@as(usize, 0), slot.report_buf.len);

    storeReportLocked(&slot, "{\"c\":3}");
    try std.testing.expectEqualStrings("{\"c\":3}", slot.report_buf);
    storeReportLocked(&slot, "");
}

test "agent: drainRunningSlots stops running tasks before shutdown" {
    const st = &global_agent_state;
    resetSlotsForTest(st);
    st.acquire();
    st.slots[2].id = 501;
    st.slots[2].status = .RUNNING;
    st.slots[2].running = true;
    st.release();

    const d = drainRunningSlots();
    try std.testing.expectEqual(@as(usize, 1), d.inflight);
    // 线程收尾快于排空步长时 leftover 归零；超时分支由 SHUTDOWN_DRAIN_BUDGET_NS 兜底，
    // 不在单测里真等 5s（用例只验证"打标记 + 有界等待"这套语义）
    try std.testing.expectEqual(@as(usize, 0), d.leftover);

    st.acquire();
    defer st.release();
    try std.testing.expect(!st.slots[2].running);
    try std.testing.expect(st.slots[2].stop_requested.load(.acquire));
    try std.testing.expectEqual(AgentTaskStatus.COMPLETED, st.slots[2].status);
    resetSlotsForTest(st);
}

test "agent: agent slot gate enforces max_tasks and refuses busy slots" {
    const st = &global_agent_state;
    resetSlotsForTest(st);
    st.max_tasks = 2;

    st.acquire();
    defer st.release();

    const a = st.allocSlotLocked();
    try std.testing.expectEqual(@as(?usize, 0), a);
    st.slots[0].id = st.next_id;
    st.next_id += 1;
    st.slots[0].running = true;

    const b = st.allocSlotLocked();
    try std.testing.expectEqual(@as(?usize, 1), b);
    st.slots[1].id = st.next_id;
    st.next_id += 1;
    st.slots[1].running = true;

    // 额度用满：第三个必须拿不到槽（dispatch 会回 429 而不是排队）
    try std.testing.expectEqual(@as(?usize, null), st.allocSlotLocked());

    // 已标终态但线程未收尾 → 仍不可复用，否则旧线程回填会污染新任务
    st.slots[0].running = false;
    st.slots[0].thread_alive = true;
    try std.testing.expectEqual(@as(?usize, null), st.allocSlotLocked());
    st.slots[0].thread_alive = false;
    // 释放后不复用 0 号槽，而是优先领未用过的新槽：把终态结果多留一会儿，
    // 便于编排侧补查（16 个槽用完才会回头覆盖最旧的终态槽）
    try std.testing.expectEqual(@as(?usize, 2), st.allocSlotLocked());

    // max_tasks=1 语义：一个在跑就彻底拒绝（旧行为回归防护）
    st.max_tasks = 1;
    resetSlotsForTest(st);
    st.slots[0].id = 9;
    st.slots[0].running = true;
    try std.testing.expectEqual(@as(?usize, null), st.allocSlotLocked());
    resetSlotsForTest(st);
}

test "agent: agent stop targets one slot by id and never touches siblings" {
    const st = &global_agent_state;
    resetSlotsForTest(st);
    st.max_tasks = 2;

    st.acquire();
    defer st.release();
    st.slots[0] = .{ .id = 11, .status = .RUNNING, .running = true, .thread_alive = true };
    st.slots[1] = .{ .id = 12, .status = .RUNNING, .running = true, .thread_alive = true };

    requestStopLocked(&st.slots[0]);
    try std.testing.expect(st.slots[0].stop_requested.load(.acquire));
    try std.testing.expect(!st.slots[1].stop_requested.load(.acquire));
    try std.testing.expectEqual(AgentTaskStatus.COMPLETED, st.slots[0].status);
    try std.testing.expectEqual(AgentTaskStatus.RUNNING, st.slots[1].status);
    // 终态立刻可见，但槽要等线程收尾才释放（busy 仍算 2）
    try std.testing.expect(!st.slots[0].running);
    try std.testing.expectEqual(@as(usize, 2), st.busyCountLocked());
    st.slots[0].thread_alive = false;
    try std.testing.expectEqual(@as(usize, 1), st.busyCountLocked());
    resetSlotsForTest(st);
}

test "agent: agent status without task id reads the last allocated slot" {
    const st = &global_agent_state;
    resetSlotsForTest(st);
    st.acquire();
    defer st.release();

    const idx = st.allocSlotLocked().?;
    resetSlotLocked(&st.slots[idx], st.next_id);
    st.next_id += 1;
    st.slots[idx].qps = 1234.5;
    const cur = st.primarySlotLocked();
    try std.testing.expectEqual(@as(usize, 0), idx);
    try std.testing.expectEqual(&st.slots[0], cur);
    try std.testing.expectEqual(@as(f64, 1234.5), cur.qps);
    // findSlotLocked 只认非 0 id，0 永远表示"从未使用"
    try std.testing.expect(cur.id != 0);
    try std.testing.expect(st.findSlotLocked(cur.id) == cur);
    try std.testing.expect(st.findSlotLocked(0) == null);
    try std.testing.expect(st.findSlotLocked(999999) == null);
    resetSlotsForTest(st);
}

test "agent: resolveMaxTasks clamps into [1, MAX_TASK_SLOTS] and keeps CLI precedence" {
    // 越界与非法输入都必须落在合法区间，不能退化成"永远拒绝"
    try std.testing.expectEqual(@as(usize, 1), resolveMaxTasks(0));
    try std.testing.expectEqual(@as(usize, 1), resolveMaxTasks(1));
    try std.testing.expectEqual(@as(usize, 4), resolveMaxTasks(4));
    try std.testing.expectEqual(@as(usize, MAX_TASK_SLOTS), resolveMaxTasks(MAX_TASK_SLOTS + 100));
}

test "agent: parseTaskIdParam reads query and ignores junk" {
    try std.testing.expectEqual(@as(?u64, null), parseTaskIdParam("/agent/v1/task/status"));
    try std.testing.expectEqual(@as(?u64, 42), parseTaskIdParam("/agent/v1/task/status?task=42"));
    try std.testing.expectEqual(@as(?u64, 7), parseTaskIdParam("/agent/v1/task/stop?foo=1&task=7&bar=2"));
    // 非法 id 必须回 null 走默认槽，不能停错槽
    try std.testing.expectEqual(@as(?u64, null), parseTaskIdParam("/agent/v1/task/stop?task=abc"));
    try std.testing.expectEqual(@as(?u64, null), parseTaskIdParam("/agent/v1/task/stop?task="));
}

/// 测试专用：把全局槽复位，避免用例间串状态（report_buf 归 c_allocator，
/// 测试里不挂报告，直接整体置零即可）
fn resetSlotsForTest(st: *AgentState) void {
    st.max_tasks = 1;
    st.last_slot = 0;
    st.next_id = 1;
    for (&st.slots) |*sl| sl.* = .{};
}
