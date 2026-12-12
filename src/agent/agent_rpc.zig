//! Agent RPC 路由与 dispatch 处理。
//!
//! 从 agent.zig 拆出（按 RPC 生命周期职责重构）。状态经 `*AgentState` 注入，
//! 任务线程启动经 `Deps.start_task` 注入，避免反向依赖 agent.zig。

const std = @import("std");
const build_options = @import("build_options");
const security = @import("../security/guard.zig");
const http_request = @import("../proto/http_request.zig");
const time = @import("../stats/time.zig");
const timeseries = @import("../report/timeseries.zig");
const agent_http = @import("agent_http.zig");
const agent_lifecycle = @import("agent_lifecycle.zig");
const agent_task_spec = @import("agent_task_spec.zig");
const sample_spool = @import("sample_spool.zig");
const sendAgentJson = agent_http.sendAgentJson;
const handleSourceProbe = agent_http.handleSourceProbe;
const parseSampleCursor = agent_http.parseSampleCursor;
const parseTaskIdParam = agent_http.parseTaskIdParam;
const readPhaseTag = agent_http.readPhaseTag;
const parseTaskSpec = agent_task_spec.parseTaskSpec;
const requestStopLocked = agent_lifecycle.requestStopLocked;
const resetSlotLocked = agent_lifecycle.resetSlotLocked;
const agent_state = @import("agent_state.zig");
const AgentState = agent_state.AgentState;
const TaskSlot = agent_state.TaskSlot;

const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("unistd.h");
});

const StartTask = *const fn (allocator: std.mem.Allocator, url: []const u8, proto: []const u8, spec: agent_task_spec.TaskSpec, slot: *TaskSlot, st: *AgentState) void;

pub const Deps = struct {
    start_task: StartTask,
};

/// 线程入口：`std.Thread.spawn` 要求 comptime 函数，把运行时注入的任务函数
/// 指针作为参数传入，由本入口在子线程内调用，保持依赖注入边界。
fn startTaskThread(
    allocator: std.mem.Allocator,
    url: []const u8,
    proto: []const u8,
    spec: agent_task_spec.TaskSpec,
    slot: *TaskSlot,
    st: *AgentState,
    start_task: StartTask,
) void {
    start_task(allocator, url, proto, spec, slot, st);
}

pub fn handle(allocator: std.mem.Allocator, fd: c_int, st: *AgentState, deps: Deps) !void {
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
            st.acquire();
            const busy = st.busyCountLocked();
            st.release();
            var buf: [384]u8 = undefined;
            const fallback = "{\"status\":\"HEALTHY\",\"role\":\"LOAD_GENERATOR\"}";
            const json = std.fmt.bufPrint(&buf, "{{\"status\":\"HEALTHY\",\"role\":\"LOAD_GENERATOR\",\"cpu_cores\":{d},\"port\":{d},\"git_sha\":\"{s}\",\"max_tasks\":{d},\"busy_tasks\":{d}}}", .{ cores, st.port, build_options.git_sha, st.max_tasks, busy }) catch fallback;
            return sendAgentJson(fd, 200, json);
        } else if (std.mem.startsWith(u8, path, "/agent/v1/task/status")) {
            // 带 ?task=<id> 定位具体槽；不带 id 时读"最近一次分配的槽"。
            // 已完成任务把子进程的完整 JSON 报告一并回传：分布式聚合需要
            // latency_buckets/latency_stats 才能算出真实分位。
            st.acquire();
            defer st.release();
            const want_id = parseTaskIdParam(path) catch return sendAgentJson(fd, 400, "{\"status\":\"error\",\"message\":\"invalid task id\"}");
            const cur = if (want_id) |id|
                st.findSlotLocked(id) orelse return sendAgentJson(fd, 404, "{\"status\":\"error\",\"message\":\"task not found\"}")
            else
                st.primarySlotLocked();
            const cursor = parseSampleCursor(path) catch return sendAgentJson(fd, 400, "{\"status\":\"error\",\"message\":\"invalid sample cursor\"}");
            const sample_page = if (cursor) |offset| blk: {
                const sample_fd = cur.sample_fd orelse break :blk null;
                break :blk try sample_spool.readPage(allocator, sample_fd, offset);
            } else null;
            defer if (sample_page) |page| allocator.free(page);
            var report_field: ?[]u8 = null;
            defer if (report_field) |rf| allocator.free(rf);
            if (cur.report_buf.len > 0) {
                report_field = try std.fmt.allocPrint(allocator, ",\"report\":{s}", .{cur.report_buf});
            }
            var sample_buffer: [2 * timeseries.max_histogram_row_bytes]u8 = undefined;
            const tail = if (cur.sample_fd) |sample_fd| sample_spool.latest(sample_fd, &sample_buffer) else null;
            const budget_exceeded = if (tail) |line| std.mem.eql(u8, line, std.mem.trimEnd(u8, timeseries.budget_marker, "\n")) else false;
            const sample = if (budget_exceeded) null else tail;
            const sample_loss = if (budget_exceeded)
                timeseries.SampleLoss.budget_exceeded
            else if (cur.sample_fd != null and !cur.running and tail == null)
                timeseries.SampleLoss.spool_unavailable
            else
                cur.sample_loss;
            const phase = if (sample) |row| readPhaseTag(row) else null;
            const tasks_json = try renderTaskList(allocator, st);
            defer allocator.free(tasks_json);
            const resp_json = try std.fmt.allocPrint(allocator, "{{\"status\":\"{s}\",\"running\":{any},\"stop_requested\":{any},\"qps\":{d:.1},\"p50_ms\":{d:.2},\"p99_ms\":{d:.2},\"errors\":{d},\"git_sha\":\"{s}\",\"task_id\":{d},\"max_tasks\":{d},\"busy_tasks\":{d},\"tasks\":{s},\"phase\":{s},\"sample\":{s},\"sample_page\":{s},\"sample_loss\":{s},\"wall_clock_ns\":{d}{s}}}", .{
                @tagName(cur.status),
                cur.running,
                cur.running and cur.stop_requested.load(.acquire),
                cur.qps,
                cur.p50_ms,
                cur.p99_ms,
                cur.errors,
                build_options.git_sha,
                cur.id,
                st.max_tasks,
                st.busyCountLocked(),
                tasks_json,
                phase orelse "null",
                if (phase == null) sample orelse "null" else "null",
                sample_page orelse "null",
                if (sample_loss) |loss| switch (loss) {
                    inline else => |value| "\"" ++ @tagName(value) ++ "\"",
                } else "null",
                time.wallNs(),
                if (report_field) |rf| rf else "",
            });
            defer allocator.free(resp_json);
            return sendAgentJson(fd, 200, resp_json);
        }
    } else if (std.mem.eql(u8, method, "POST")) {
        // P3-16: 鉴权检查——如果配置了 API Token，验证 Authorization 头
        if (st.api_token) |expected| {
            const raw = http_request.header(req, "authorization") orelse
                return sendAgentJson(fd, 401, "{\"status\":\"error\",\"message\":\"missing authorization header\"}");
            if (!std.ascii.startsWithIgnoreCase(raw, "Bearer ") or !security.tokenEquals(expected, raw[7..])) {
                return sendAgentJson(fd, 401, "{\"status\":\"error\",\"message\":\"invalid api token\"}");
            }
        }

        if (std.mem.eql(u8, path, "/agent/v1/probe/source")) return handleSourceProbe(fd, req);
        if (std.mem.startsWith(u8, path, "/agent/v1/task/dispatch")) {
            return handleDispatch(allocator, fd, req, st, deps);
        } else if (std.mem.startsWith(u8, path, "/agent/v1/task/stop")) {
            // 带 ?task=<id> 只停那一个槽；不带 id 停全部占用中的槽。
            // 旧实现是全局 bool，多任务下停 A 会连带杀掉 B（评审 P2-10）。
            const want_id = parseTaskIdParam(path) catch return sendAgentJson(fd, 400, "{\"status\":\"error\",\"message\":\"invalid task id\"}");
            st.acquire();
            var stopped: usize = 0;
            if (want_id) |id| {
                if (st.findSlotLocked(id)) |sl| {
                    if (sl.running) {
                        requestStopLocked(sl);
                        stopped += 1;
                    }
                } else {
                    st.release();
                    return sendAgentJson(fd, 404, "{\"status\":\"error\",\"message\":\"task not found\"}");
                }
            } else {
                for (&st.slots) |*sl| {
                    if (sl.running) {
                        requestStopLocked(sl);
                        stopped += 1;
                    }
                }
            }
            const busy_after = st.busyCountLocked();
            st.release();

            var sbuf: [128]u8 = undefined;
            const resp = std.fmt.bufPrint(&sbuf, "{{\"status\":\"STOP_REQUESTED\",\"stopped_tasks\":{d},\"busy_tasks\":{d}}}", .{ stopped, busy_after }) catch
                "{\"status\":\"STOP_REQUESTED\",\"message\":\"Task halt requested\"}";
            return sendAgentJson(fd, 200, resp);
        }
    }

    const not_found = "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n\r\nNot Found";
    _ = c.send(fd, not_found.ptr, not_found.len, 0);
}

fn handleDispatch(allocator: std.mem.Allocator, fd: c_int, req: []const u8, st: *AgentState, deps: Deps) !void {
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
    st.acquire();
    const slot_idx = st.allocSlotLocked();
    if (slot_idx == null) {
        const busy = st.busyCountLocked();
        const limit = st.max_tasks;
        st.release();
        var gbuf: [192]u8 = undefined;
        const gmsg = std.fmt.bufPrint(&gbuf, "{{\"status\":\"error\",\"message\":\"agent concurrency limit reached\",\"busy_tasks\":{d},\"max_tasks\":{d}}}", .{ busy, limit }) catch
            "{\"status\":\"error\",\"message\":\"a task is already running\"}";
        return sendAgentJson(fd, 429, gmsg);
    }
    const slot = &st.slots[slot_idx.?];
    const task_id = st.next_id;
    resetSlotLocked(slot, task_id);
    st.next_id += 1;
    slot.status = .SCHEDULED;
    slot.running = true;
    slot.thread_alive = true; // 槽在新线程收尾前不得再次分配
    slot.t0_timestamp_ns = spec.t0_ns;
    slot.concurrency = spec.concurrency;
    slot.duration_s = spec.duration_s;
    st.release();

    var handed_off = false;
    defer if (!handed_off) {
        st.acquire();
        slot.running = false;
        slot.thread_alive = false;
        slot.status = .FAILED;
        st.release();
    };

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

    const thread = std.Thread.spawn(.{}, startTaskThread, .{ allocator, owned_url, owned_proto, owned_spec, slot, st, deps.start_task }) catch {
        for (owned_extra) |a| allocator.free(a);
        if (owned_extra.len > 0) allocator.free(owned_extra);
        allocator.free(owned_url);
        allocator.free(owned_proto);
        return sendAgentJson(fd, 500, "{\"status\":\"error\",\"message\":\"failed to spawn task thread\"}");
    };

    handed_off = true;
    thread.detach();

    // 202 Accepted：任务已调度（等待 T0 栅栏后真实执行），绝不伪造完成指标。
    // 回带 task_id：多任务并发时调用方要靠它区分 stop/status 的目标槽。
    var rbuf: [256]u8 = undefined;
    const r202 = std.fmt.bufPrint(&rbuf, "{{\"status\":\"ACCEPTED\",\"state\":\"SCHEDULED\",\"task_id\":{d},\"message\":\"task scheduled; await T0 barrier then run real benchmark (poll /agent/v1/task/status?task={d})\"}}", .{ task_id, task_id }) catch
        "{\"status\":\"ACCEPTED\",\"state\":\"SCHEDULED\"}";
    return sendAgentJson(fd, 202, r202);
}

/// 后台线程：等待 T0 纳秒栅栏 -> 以自身二进制跑真实压测子进程 -> 解析真指标回填
fn renderTaskList(allocator: std.mem.Allocator, st: *AgentState) ![]u8 {
    var list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer list.deinit(allocator);
    try list.appendSlice(allocator, "[");
    for (&st.slots) |*sl| {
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
