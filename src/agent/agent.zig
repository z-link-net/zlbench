//! Agent 常驻 daemon 主体：任务槽管理、RPC 服务与压测子进程编排。
const std = @import("std");
const build_options = @import("build_options");
const http_request = @import("../proto/http_request.zig");
const address = @import("../proto/address.zig");
const timeseries = @import("../report/timeseries.zig");
const signals = @import("../signals.zig");
const time = @import("../stats/time.zig");
const cli = @import("../cli.zig");
const metrics_mod = @import("../stats/metrics.zig");
const security = @import("../security/guard.zig");
const remote_exec = @import("../orchestrator/remote_exec.zig");
const swallowed = @import("../swallowed.zig");
const sample_spool = @import("sample_spool.zig");
const agent_task_spec = @import("agent_task_spec.zig");
const agent_http = @import("agent_http.zig");
const agent_rpc = @import("agent_rpc.zig");
const agent_task = @import("agent_task.zig");
const parseSampleCursor = agent_http.parseSampleCursor;
const parseTaskIdParam = agent_http.parseTaskIdParam;
const readPhaseTag = agent_http.readPhaseTag;
const handleSourceProbe = agent_http.handleSourceProbe;
const sendAgentJson = agent_http.sendAgentJson;
const sendAll = agent_http.sendAll;
const TaskSpec = agent_task_spec.TaskSpec;
const parseTaskSpec = agent_task_spec.parseTaskSpec;
const numField = agent_task_spec.numField;
const numFloatField = agent_task_spec.numFloatField;
const os_paths = @import("../os_paths.zig");

pub const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("arpa/inet.h");
    @cInclude("unistd.h");
    @cInclude("fcntl.h");
    @cInclude("poll.h");
    @cInclude("errno.h");
    @cInclude("stdlib.h");
    @cInclude("sys/time.h");
});

extern "c" fn mkostemp(template: [*:0]u8, flags: c_int) c_int;
const agent_state = @import("agent_state.zig");
pub const AgentTaskStatus = agent_state.AgentTaskStatus;
pub const MAX_TASK_SLOTS = agent_state.MAX_TASK_SLOTS;
pub const TaskSlot = agent_state.TaskSlot;
pub const AgentState = agent_state.AgentState;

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
    const budget = resolveSampleSetting("ZLBENCH_AGENT_SAMPLE_MAX_BYTES", global_agent_state.sample_max_bytes, timeseries.budget_marker.len, 1024 * 1024 * 1024);
    const ttl_s = resolveSampleSetting("ZLBENCH_AGENT_SAMPLE_TTL_SECONDS", 3600, 1, 7 * 86400);
    global_agent_state.sample_max_bytes = budget;
    global_agent_state.sample_ttl_ns = @as(u64, ttl_s) * std.time.ns_per_s;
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
    const bind_all = security.isWildcardBind(bind_ip);

    if (!security.isLoopbackBind(bind_ip) and global_agent_state.api_token == null) {
        if (!security.insecureBindOverride()) {
            std.debug.print(
                "Security:           [FATAL] agent 绑定 {s}（非回环）但 ZLBENCH_API_TOKEN 未设置，拒绝启动。\n" ++
                    "                    修复：export ZLBENCH_API_TOKEN=<token>，或只绑回环（--host 127.0.0.1）。\n" ++
                    "                    显式承担风险继续：export ZLBENCH_INSECURE_UNAUTH_BIND=1（仍不建议）。\n",
                .{if (bind_ip.len == 0) "::" else bind_ip},
            );
            std.process.exit(2);
        }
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
        const sec_msg = if (security.insecureBindOverride() and !security.isLoopbackBind(bind_ip))
            "[WARN] ZLBENCH_INSECURE_UNAUTH_BIND=1 已显式放行未鉴权非回环绑定 —— agent RPC 处于未鉴权开放状态，仅限可信内网使用"
        else
            "token auth OFF (loopback bind)";
        std.debug.print("Security:           {s}\n", .{sec_msg});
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
    var listener: c.pollfd = .{ .fd = sock_fd, .events = c.POLLIN, .revents = 0 };
    var next_sample_cleanup_ns: u64 = 0;

    while (true) {
        if (signals.requested()) {
            const drain = drainRunningSlots();
            global_agent_state.acquire();
            for (&global_agent_state.slots) |*slot| {
                if (!slot.running and !slot.thread_alive) resetSlotLocked(slot, 0);
            }
            global_agent_state.release();
            if (drain.inflight == 0) {
                std.debug.print("Agent: 收到终止信号，关闭 RPC 监听并退出\n", .{});
            } else {
                std.debug.print("Agent: 收到终止信号，已通知 {d} 个在跑任务收尾（未排空 {d} 个），关闭 RPC 监听并退出\n", .{ drain.inflight, drain.leftover });
            }
            break;
        }
        const now = time.nanoTimestamp();
        if (now >= next_sample_cleanup_ns) {
            global_agent_state.acquire();
            for (&global_agent_state.slots) |*slot| {
                if (slot.sample_release_ns != 0 and now >= slot.sample_release_ns) {
                    closeSample(slot);
                    slot.sample_release_ns = 0;
                    slot.sample_loss = .retention_expired;
                }
            }
            global_agent_state.release();
            next_sample_cleanup_ns = now +| std.time.ns_per_s;
        }
        if (c.poll(&listener, 1, 1000) <= 0 or (listener.revents & c.POLLIN) == 0) continue;
        var client_len: c.socklen_t = @sizeOf(c.sockaddr_storage);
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

        agent_rpc.handle(allocator, client_fd, &global_agent_state, .{ .start_task = agent_task.run }) catch {
            swallowed.note(.agent_rpc);
        };
    }
}

const agent_lifecycle = @import("agent_lifecycle.zig");
const ShutdownDrain = agent_lifecycle.ShutdownDrain;

fn storeReportLocked(slot: *TaskSlot, report: []const u8) void {
    agent_lifecycle.storeReport(slot, report);
}

fn requestStopLocked(slot: *TaskSlot) void {
    agent_lifecycle.requestStopLocked(slot);
}

fn drainRunningSlots() ShutdownDrain {
    return agent_lifecycle.drainRunningSlots(&global_agent_state);
}

fn resetSlotLocked(slot: *TaskSlot, id: u64) void {
    agent_lifecycle.resetSlotLocked(slot, id);
}

fn closeSample(slot: *TaskSlot) void {
    agent_lifecycle.closeSample(slot);
}

fn resolveSampleSetting(name: [*:0]const u8, default: usize, min: usize, max: usize) usize {
    const raw = c.getenv(name) orelse return default;
    const value = std.fmt.parseInt(usize, std.mem.span(raw), 10) catch return default;
    return std.math.clamp(value, min, max);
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
    try std.testing.expectEqual(AgentTaskStatus.STOPPED, st.slots[2].status);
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
    try std.testing.expectEqual(AgentTaskStatus.RUNNING, st.slots[0].status);
    try std.testing.expectEqual(AgentTaskStatus.RUNNING, st.slots[1].status);
    // 槽位保持活跃，直到其 worker 存入终态报告。
    try std.testing.expect(st.slots[0].running);
    try std.testing.expectEqual(@as(usize, 2), st.busyCountLocked());
    st.slots[0].running = false;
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

test "agent: only an absent task ID selects the default" {
    try std.testing.expectEqual(@as(?u64, null), try parseTaskIdParam("/agent/v1/task/status"));
    try std.testing.expectEqual(@as(?u64, 42), try parseTaskIdParam("/agent/v1/task/status?task=42"));
    try std.testing.expectEqual(@as(?u64, 7), try parseTaskIdParam("/agent/v1/task/stop?foo=1&task=7&bar=2"));
    for ([_][]const u8{ "abc", "", "0", "1&task=2" }) |param| {
        var buf: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "/agent/v1/task/stop?task={s}", .{param});
        try std.testing.expectError(error.InvalidTaskId, parseTaskIdParam(path));
    }
}

/// 测试专用：把全局槽复位，避免用例间串状态（report_buf 归 c_allocator，
/// 测试里不挂报告，直接整体置零即可）
fn resetSlotsForTest(st: *AgentState) void {
    st.max_tasks = 1;
    st.last_slot = 0;
    st.next_id = 1;
    for (&st.slots) |*sl| sl.* = .{};
}
