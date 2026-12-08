//! Agent 任务执行路径：dispatch、状态轮询、采样分页与报告回填。
//!
//! 从 cluster_worker.zig 的 WorkerCtx 方法中拆出（agent 路径）。以 `anytype`
//! 接收 WorkerCtx，避免 worker 类型与新模块形成循环依赖。

const std = @import("std");
const build_options = @import("build_options");
const time = @import("../stats/time.zig");
const timeseries = @import("../report/timeseries.zig");
const metrics = @import("../stats/metrics.zig");
const runner = @import("../scenarios/runner.zig");
const remote_args = @import("remote_args.zig");
const RemoteParams = remote_args.RemoteParams;
const buildAgentBodyObserved = remote_args.buildAgentBodyObserved;
const NODE_TIMEOUT_GRACE_S = remote_args.NODE_TIMEOUT_GRACE_S;
const cluster_agent = @import("cluster_agent.zig");
const lookupAgent = cluster_agent.lookupAgent;
const sendAgentRpc = cluster_agent.sendAgentRpc;
const agentBuildMatches = cluster_agent.agentBuildMatches;
const agentTaskId = cluster_agent.agentTaskId;
const readRemoteNumber = cluster_agent.readRemoteNumber;
const applyRemoteClientMetrics = cluster_agent.applyRemoteClientMetrics;
const acceptedTaskId = cluster_agent.acceptedTaskId;
const cluster_types = @import("cluster_types.zig");
const LiveInterval = cluster_types.LiveInterval;
const LiveEndpoint = cluster_types.LiveEndpoint;
const cluster_result = @import("cluster_result.zig");
const ClockReading = cluster_result.ClockReading;
const readClockCheck = cluster_result.readClockCheck;
const stateFromPhase = cluster_result.stateFromPhase;
const parseLiveInterval = cluster_result.parseLiveInterval;
const readWorkerCpuIds = cluster_result.readWorkerCpuIds;
const readFailureHistogram = cluster_result.readFailureHistogram;

pub fn runViaAgent(self: anytype) !void {
    const host = self.endpoint.ssh_host;
    const port = self.zl_cfg.cluster.agent_port;
    const addresses = try lookupAgent(self.allocator, host, port);
    defer cluster_agent.freeAddresses(addresses);

    const authority = if (std.mem.indexOfScalar(u8, host, ':') != null)
        try std.fmt.allocPrint(self.allocator, "[{s}]:{d}", .{ host, port })
    else
        try std.fmt.allocPrint(self.allocator, "{s}:{d}", .{ host, port });
    defer self.allocator.free(authority);

    const token = if (std.c.getenv("ZLBENCH_API_TOKEN")) |p| std.mem.span(p) else "";
    if (std.mem.indexOfAny(u8, token, "\r\n") != null) return error.InvalidAgentToken;
    const auth = if (token.len > 0) try std.fmt.allocPrint(self.allocator, "Authorization: Bearer {s}\r\n", .{token}) else "";
    defer if (auth.len > 0) self.allocator.free(auth);

    const params = RemoteParams.from(
        self.base_cli_cfg,
        self.endpoint.bind_ip,
        self.assigned_conns,
        @max(1, @min(self.base_cli_cfg.threads, self.assigned_conns)),
        self.start_at_ns,
    );
    const body = try buildAgentBodyObserved(self.allocator, params, self.observer != null);
    defer self.allocator.free(body);
    const dispatch = try std.fmt.allocPrint(
        self.allocator,
        "POST /agent/v1/task/dispatch HTTP/1.1\r\nHost: {s}\r\n{s}Content-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ authority, auth, body.len, body },
    );
    defer self.allocator.free(dispatch);

    // Allocate all report space before admitting work on the agent.
    const backfill = if (self.observer) |watch| watch.backfill_agent_samples else false;
    const page_budget: usize = if (backfill) 5 * timeseries.max_histogram_row_bytes else 0;
    const response = try self.allocator.alloc(u8, 4 * 1024 * 1024 + 8192 + page_budget);
    defer self.allocator.free(response);
    const stop_buf = try self.allocator.alloc(u8, authority.len + auth.len + 256);
    defer self.allocator.free(stop_buf);

    const check_build = self.zl_cfg.cluster.sha_check and !std.mem.eql(u8, build_options.git_sha, "unknown");
    if (check_build) {
        if (self.cancelRequested()) return error.Canceled;
        var health_buf: [512]u8 = undefined;
        const health_request = try std.fmt.bufPrint(&health_buf, "GET /agent/v1/health HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{authority});
        const health = try sendAgentRpc(addresses, health_request, response);
        if (health.code != 200) return error.AgentBuildMismatch;
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, health.body, .{});
        defer parsed.deinit();
        if (parsed.value != .object or !agentBuildMatches(parsed.value.object)) return error.AgentBuildMismatch;
    }

    if (self.cancelRequested()) return error.Canceled;
    const accepted = try sendAgentRpc(addresses, dispatch, response);
    if (accepted.code != 202) {
        self.diag_buf = std.fmt.allocPrint(self.allocator, "agent dispatch rejected: HTTP {d}", .{accepted.code}) catch null;
        self.result.error_msg = self.diag_buf;
        return error.AgentDispatchRejected;
    }
    const task_id = try acceptedTaskId(self.allocator, accepted.body);
    self.publish(.scheduled, null);

    const stop_request = try std.fmt.bufPrint(stop_buf, "POST /agent/v1/task/stop?task={d} HTTP/1.1\r\nHost: {s}\r\n{s}Content-Length: 0\r\nConnection: close\r\n\r\n", .{ task_id, authority, auth });
    var status_buf: [512]u8 = undefined;
    var sample_cursor: u64 = 0;

    var terminal = false;
    var stop_acknowledged = false;
    defer if (!terminal and !stop_acknowledged) {
        _ = sendAgentRpc(addresses, stop_request, response) catch null;
    };

    const wait_s = self.base_cli_cfg.duration_s + self.base_cli_cfg.warmup_s + NODE_TIMEOUT_GRACE_S;
    const deadline_ns = time.nanoTimestamp() + @as(u64, @intFromFloat(wait_s * 1_000_000_000.0));
    var cancellation_deadline: ?u64 = null;
    var next_poll_ns: u64 = 0;
    while (time.nanoTimestamp() < (cancellation_deadline orelse deadline_ns)) {
        const now = time.nanoTimestamp();
        if (self.cancelRequested() and cancellation_deadline == null) {
            cancellation_deadline = now + 9_000_000_000;
            next_poll_ns = now;
        }
        if (now < next_poll_ns) {
            time.sleepNs(@min(next_poll_ns - now, 50_000_000));
            continue;
        }
        next_poll_ns = now + 500_000_000;
        if (cancellation_deadline != null and !stop_acknowledged) {
            if (sendAgentRpc(addresses, stop_request, response)) |stop| {
                if (stop.code == 404) return error.AgentTaskExpired;
                stop_acknowledged = stop.code == 200;
            } else |_| {}
        }

        const status_request = if (backfill)
            try std.fmt.bufPrint(&status_buf, "GET /agent/v1/task/status?task={d}&sample_cursor={d} HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{ task_id, sample_cursor, authority })
        else
            try std.fmt.bufPrint(&status_buf, "GET /agent/v1/task/status?task={d} HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{ task_id, authority });
        const clock_start = if (self.observer != null) ClockReading.capture() else null;
        const status = sendAgentRpc(addresses, status_request, response) catch {
            self.publish(.disconnected, null);
            continue;
        };
        const clock_end = if (self.observer != null) ClockReading.capture() else null;
        if (status.code == 404) return error.AgentTaskExpired;
        if (status.code != 200) return error.AgentStatusRejected;
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, status.body, .{}) catch return error.InvalidAgentStatus;
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidAgentStatus;
        const obj = parsed.value.object;
        if (agentTaskId(obj) != task_id) return error.MismatchedAgentTask;

        if (check_build and !agentBuildMatches(obj)) return error.AgentBuildMismatch;
        if (readClockCheck(obj, clock_start, clock_end)) |probe| self.observeClock(probe);

        const state = obj.get("status") orelse return error.InvalidAgentStatus;
        if (state != .string) return error.InvalidAgentStatus;
        const completed = std.mem.eql(u8, state.string, "COMPLETED");
        const stopped = std.mem.eql(u8, state.string, "STOPPED");
        const failed = std.mem.eql(u8, state.string, "FAILED");
        if (obj.get("sample_loss")) |value| {
            if (value == .string) self.sample_loss = std.meta.stringToEnum(timeseries.SampleLoss, value.string);
        }
        var paged = false;
        if (backfill) {
            if (obj.get("sample_page")) |page| {
                if (page == .object) {
                    paged = true;
                    if (try ingestAgentPage(self, page.object, &sample_cursor)) {
                        next_poll_ns = 0;
                        continue;
                    }
                }
            }
        }
        if (!completed and !failed and !stopped) {
            var interval: ?LiveInterval = null;
            var phase: ?runner.Phase = null;
            if (self.observer != null) {
                if (obj.get("phase")) |value| {
                    if (value == .string) phase = std.meta.stringToEnum(runner.Phase, value.string);
                }
                if (obj.get("sample")) |sample| {
                    if (!paged) interval = parseLiveInterval(self.allocator, sample);
                }
            }
            const stop_pending = if (obj.get("stop_requested")) |value| value == .bool and value.bool else false;
            const live_state: @FieldType(LiveEndpoint, "state") = if (stop_pending) .stopping else if (phase) |stage| stateFromPhase(stage) else if (interval != null or (paged and self.live_state == .measuring)) .measuring else if (std.mem.eql(u8, state.string, "SCHEDULED")) .scheduled else .running;
            self.publish(live_state, interval);
            continue;
        }
        terminal = true;
        self.reported_stopped = stopped;
        if (obj.get("report")) |report| self.applyReport(report);
        self.result.success = completed and self.result.remote_valid;
        if (!self.result.success) self.result.error_msg = if (stopped) "agent task stopped" else "agent task failed or report invalid";
        return;
    }
    return if (cancellation_deadline != null) error.Canceled else error.AgentTaskTimeout;
}

pub fn ingestAgentPage(self: anytype, page: std.json.ObjectMap, cursor: *u64) !bool {
    const next = page.get("next_cursor") orelse return error.InvalidAgentStatus;
    const more = page.get("more") orelse return error.InvalidAgentStatus;
    const items = page.get("items") orelse return error.InvalidAgentStatus;
    if (next != .integer or next.integer < 0 or more != .bool or items != .array) return error.InvalidAgentStatus;
    const offset: u64 = @intCast(next.integer);
    if (offset < cursor.* or (offset == cursor.* and (more.bool or items.array.items.len > 0))) return error.InvalidAgentStatus;
    for (items.array.items) |value| {
        if (parseLiveInterval(self.allocator, value)) |sample| self.publish(.measuring, sample);
    }
    cursor.* = offset;
    return more.bool;
}

/// 共用同一份解析，避免两条分发路径的字段集合各自演化后漂移。
pub fn applyReport(self: anytype, root: std.json.Value) void {
    if (root != .object) return;
    if (root.object.get("worker_cpu_ids")) |value| {
        if (self.base_cli_cfg.collect_worker_affinity) {
            const threads = @max(1, @min(self.base_cli_cfg.threads, self.assigned_conns));
            if (readWorkerCpuIds(self.allocator, value, threads)) |ids| {
                if (self.result.worker_cpu_ids) |old| self.allocator.free(old);
                self.result.worker_cpu_ids = ids;
            }
        }
    }
    self.result.qps = readRemoteNumber(root.object, "qps") orelse 0;
    self.result.mb_s = readRemoteNumber(root.object, "throughput_mb_s") orelse 0;
    self.result.duration_s = readRemoteNumber(root.object, "duration_s") orelse 0;
    self.result.drain_duration_s = readRemoteNumber(root.object, "drain_duration_s") orelse 0;
    if (root.object.get("client_softnet_drops")) |value| {
        if (value == .integer and value.integer >= 0) self.result.client_softnet_drops = @intCast(value.integer);
    }
    if (root.object.get("generator")) |value| {
        const parsed = std.json.parseFromValue(metrics.GeneratorMetrics, self.allocator, value, .{ .ignore_unknown_fields = true }) catch null;
        if (parsed) |diagnostics| {
            defer diagnostics.deinit();
            self.result.generator = diagnostics.value;
        }
    }

    var malformed_counter = false;
    inline for (.{
        "requests_sent",              "requests_completed",      "requests_failed",          "status_2xx",
        "status_3xx",                 "status_4xx",              "status_5xx",               "status_other",
        "errors_connect",             "errors_timeout",          "errors_read_write",        "requests_aborted_at_stop",
        "requests_drained_completed", "requests_drained_failed", "requests_drained_non_2xx", "bytes_sent",
        "bytes_received",
    }) |field| {
        if (root.object.get(field)) |value| {
            if (value == .integer and value.integer >= 0) {
                @field(self.result, field) = @intCast(value.integer);
            } else {
                malformed_counter = true;
            }
        }
    }
    const failure_stats = root.object.get("failed_latency_stats");
    const failure_buckets = root.object.get("failed_latency_buckets");
    self.result.failure_latency = if (failure_stats == null and failure_buckets == null)
        metrics.LatencyHistogram{}
    else
        readFailureHistogram(self.allocator, failure_stats, failure_buckets);

    // 直方图原始分布：必须 dupe（parsed 随后 deinit），缺失时聚合阶段 fail-closed
    if (root.object.get("latency_buckets")) |v| {
        if (v == .string and v.string.len > 0) {
            self.result.latency_buckets = self.allocator.dupe(u8, v.string) catch null;
        }
    }
    if (root.object.get("latency_stats")) |v| {
        if (v == .object) {
            if (v.object.get("count")) |c| {
                if (c == .integer and c.integer >= 0) self.result.latency_count = @intCast(c.integer);
            }
            if (v.object.get("min_ns")) |c| {
                if (c == .integer and c.integer >= 0) self.result.latency_min_ns = @intCast(c.integer);
            }
            if (v.object.get("max_ns")) |c| {
                if (c == .integer and c.integer >= 0) self.result.latency_max_ns = @intCast(c.integer);
            }
            if (v.object.get("sum_ns")) |c| {
                if (c == .integer and c.integer >= 0) self.result.latency_sum_ns = @intCast(c.integer);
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
    if (malformed_counter) self.result.remote_valid = false;
}
