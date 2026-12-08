//! Agent 任务执行线程：T0 栅栏 -> 子进程压测 -> 解析真实指标回填槽位。
//!
//! 从 agent.zig 拆出（任务生命周期）。状态经 `*AgentState` 注入，不直接引用全局。

const std = @import("std");
const os_paths = @import("../os_paths.zig");
const remote_exec = @import("../orchestrator/remote_exec.zig");
const time = @import("../stats/time.zig");
const sample_spool = @import("sample_spool.zig");
const agent_task_spec = @import("agent_task_spec.zig");
const agent_lifecycle = @import("agent_lifecycle.zig");
const agent_state = @import("agent_state.zig");
const TaskSpec = agent_task_spec.TaskSpec;
const numField = agent_task_spec.numField;
const numFloatField = agent_task_spec.numFloatField;
const TaskSlot = agent_state.TaskSlot;
const AgentState = agent_state.AgentState;

const c = @cImport({
    @cInclude("unistd.h");
});

pub fn run(allocator: std.mem.Allocator, url: []const u8, proto: []const u8, spec: TaskSpec, slot: *TaskSlot, st: *AgentState) void {
    defer allocator.free(url);
    defer allocator.free(proto);
    defer {
        for (spec.extra_args) |a| allocator.free(a);
        if (spec.extra_args.len > 0) allocator.free(spec.extra_args);
    }
    // 放最外层 defer：任何早退路径都要释放槽占用标记，否则槽会被永久挂住
    // （allocSlotLocked 视 thread_alive 为占用，以保证不串槽回填）。
    defer {
        st.acquire();
        slot.thread_alive = false;
        if (slot.sample_fd != null) slot.sample_release_ns = time.nanoTimestamp() +| st.sample_ttl_ns;
        st.release();
    }

    // T0 栅栏：sleep-until（带上限保护，t0 过远视为配置错误直接放弃）。
    // 必须用墙钟：t0_ns 由编排节点下发，CLOCK_MONOTONIC 的基准跨机器不可比。
    if (spec.t0_ns > 0) {
        const now = time.wallNs();
        if (spec.t0_ns > now) {
            const delta = spec.t0_ns - now;
            const max_wait_ns: u64 = 60_000_000_000; // 60s 上限
            if (delta > max_wait_ns) {
                markFailed(st, slot);
                return;
            }
            var remaining = delta;
            while (remaining > 0 and !slot.stop_requested.load(.acquire)) {
                const step = @min(remaining, 20_000_000); // 20ms 粒度以便响应 stop
                time.sleepNs(step);
                remaining -= step;
            }
            if (slot.stop_requested.load(.acquire)) {
                markStopped(st, slot);
                return;
            }
        }
    }

    if (slot.stop_requested.load(.acquire)) {
        markStopped(st, slot);
        return;
    }

    st.acquire();
    slot.status = .RUNNING;
    st.release();

    const self_exe = selfExePath(allocator) catch {
        markFailed(st, slot);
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
    const d_str = std.fmt.bufPrint(&d_buf, "{d:.3}s", .{spec.duration_s}) catch "10s";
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
    var spool_path_buf: [64]u8 = undefined;
    var spool_budget_buf: [32]u8 = undefined;
    if (i + spec.extra_args.len + 1 + @as(usize, if (spec.live_samples) 3 else 0) > argv_buf.len) {
        markFailed(st, slot);
        return;
    }
    for (spec.extra_args) |a| {
        argv_buf[i] = a;
        i += 1;
    }
    if (spec.live_samples) {
        if (sample_spool.open()) |sample_fd| {
            const spool_path = std.fmt.bufPrint(&spool_path_buf, os_paths.proc_pid_fd_fmt, .{ c.getpid(), sample_fd }) catch unreachable; // unreachable-proof: two decimal c_int values and prefix fit 64 bytes
            const spool_budget = std.fmt.bufPrint(&spool_budget_buf, "{d}", .{st.sample_max_bytes}) catch unreachable; // unreachable-proof: configured budget has at most ten digits
            st.acquire();
            slot.sample_fd = sample_fd;
            st.release();
            argv_buf[i] = "--timeseries-spool";
            argv_buf[i + 1] = spool_path;
            argv_buf[i + 2] = spool_budget;
            i += 3;
        } else {
            st.acquire();
            slot.sample_loss = .spool_unavailable;
            st.release();
        }
    }
    argv_buf[i] = "--json";
    i += 1;

    const argv = argv_buf[0..i];

    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const result = remote_exec.runCancelable(allocator, io, argv, &slot.stop_requested, .signal, 16 * 1024 * 1024, 1024 * 1024) catch {
        markFailed(st, slot);
        return;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    const exit_code = switch (result.term) {
        .exited => |code| code,
        else => {
            markFailed(st, slot);
            return;
        },
    };
    if (exit_code != 0 and exit_code != 2) {
        markFailed(st, slot);
        return;
    }

    // 解析真实 JSON 指标
    const json_start = std.mem.indexOfScalar(u8, result.stdout, '{') orelse {
        markFailed(st, slot);
        return;
    };
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, result.stdout[json_start..], .{}) catch {
        markFailed(st, slot);
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        markFailed(st, slot);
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

    st.acquire();
    slot.running = false;
    slot.status = if (slot.stop_requested.load(.acquire)) .STOPPED else if (exit_code == 0) .COMPLETED else .FAILED;
    slot.qps = qps;
    slot.p50_ms = p50;
    slot.p99_ms = p99;
    slot.errors = err_total;
    const report_slice = blk: {
        const json_end = std.mem.lastIndexOfScalar(u8, result.stdout, '}') orelse break :blk @as([]const u8, "");
        if (json_end < json_start) break :blk @as([]const u8, "");
        break :blk result.stdout[json_start .. json_end + 1];
    };
    agent_lifecycle.storeReport(slot, report_slice);
    st.release();
}

fn markFailed(st: *AgentState, slot: *TaskSlot) void {
    st.acquire();
    slot.running = false;
    slot.status = if (slot.stop_requested.load(.acquire)) .STOPPED else .FAILED;
    st.release();
}

fn markStopped(st: *AgentState, slot: *TaskSlot) void {
    st.acquire();
    slot.running = false;
    slot.status = .STOPPED;
    st.release();
}

fn selfExePath(allocator: std.mem.Allocator) ![]u8 {
    var buf: [4096]u8 = undefined;
    const n = c.readlink(os_paths.proc_self_exe, &buf, buf.len);
    if (n <= 0) return error.PathUnavailable;
    return allocator.dupe(u8, buf[0..@intCast(n)]);
}
