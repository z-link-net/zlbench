// Worker execution, agent RPC, endpoint probing, and remote report parsing.
// Split out of cluster.zig; behavior preserved verbatim.
const std = @import("std");
const cli = @import("../cli.zig");
const metrics = @import("../stats/metrics.zig");
const time = @import("../stats/time.zig");
const config_mod = @import("../config/config.zig");
const ZlbenchConfig = config_mod.ZlbenchConfig;
const address = @import("../proto/address.zig");
const Endpoint = config_mod.Endpoint;
const build_options = @import("build_options");
const http_request = @import("../proto/http_request.zig");
const timeseries = @import("../report/timeseries.zig");
const runner = @import("../scenarios/runner.zig");
const saturation = @import("../stats/saturation.zig");
const remote_exec = @import("remote_exec.zig");
const execSsh = remote_exec.execSsh;
const isSafeUrlForShell = remote_exec.isSafeUrlForShell;
const remoteDiagnostics = remote_exec.diagnostics;
const remote_args = @import("remote_args.zig");
const RemoteParams = remote_args.RemoteParams;
const buildRemoteCommandObserved = remote_args.buildRemoteCommandObserved;
const buildAgentBodyObserved = remote_args.buildAgentBodyObserved;
const NODE_TIMEOUT_GRACE_S = remote_args.NODE_TIMEOUT_GRACE_S;
const cluster_deploy = @import("cluster_deploy.zig");
const hasAddress = cluster_deploy.hasAddress;
const cluster_types = @import("cluster_types.zig");
const NodeResult = cluster_types.NodeResult;
const LiveInterval = cluster_types.LiveInterval;
const live_clock_budget_ns = cluster_types.live_clock_budget_ns;
const ClockCheck = cluster_types.ClockCheck;
const LiveEndpoint = cluster_types.LiveEndpoint;
const LiveObserver = cluster_types.LiveObserver;

/// 分布式执行工作上下文
pub const ClockReading = struct {
    monotonic_before_ns: u64,
    wall_ns: u64,
    monotonic_after_ns: u64,

    pub fn capture() ClockReading {
        const before = time.nanoTimestamp();
        const wall = time.wallNs();
        return .{ .monotonic_before_ns = before, .wall_ns = wall, .monotonic_after_ns = time.nanoTimestamp() };
    }

    fn followsWithoutStep(end: ClockReading, start: ClockReading) bool {
        if (start.wall_ns == 0 or end.wall_ns < start.wall_ns or
            start.monotonic_before_ns == 0 or start.monotonic_after_ns < start.monotonic_before_ns or
            end.monotonic_before_ns < start.monotonic_after_ns or end.monotonic_after_ns < end.monotonic_before_ns)
            return false;
        // Each wall read falls between two monotonic reads. The elapsed wall
        // time must fit the range of possible monotonic durations.
        const elapsed = end.wall_ns - start.wall_ns;
        return elapsed >= end.monotonic_before_ns - start.monotonic_after_ns and
            elapsed <= end.monotonic_after_ns - start.monotonic_before_ns;
    }
};

pub fn readClockCheck(obj: std.json.ObjectMap, started: ?ClockReading, ended: ?ClockReading) ?ClockCheck {
    const remote = obj.get("wall_clock_ns") orelse return null;
    if (remote != .integer or remote.integer <= 0) return null;
    return clockCheck(@intCast(remote.integer), started, ended);
}

fn clockCheck(remote_wall_ns: u64, started: ?ClockReading, ended: ?ClockReading) ?ClockCheck {
    const start = started orelse return null;
    const end = ended orelse return null;
    if (remote_wall_ns == 0 or !end.followsWithoutStep(start)) return null;
    // The peer sampled between the controller's sending and receiving timestamps.
    const min = std.math.cast(i64, @as(i128, remote_wall_ns) - @as(i128, end.wall_ns)) orelse return null;
    const max = std.math.cast(i64, @as(i128, remote_wall_ns) - @as(i128, start.wall_ns)) orelse return null;
    return .{ .min_offset_ns = min, .max_offset_ns = max, .out_of_budget = min > live_clock_budget_ns or max < -live_clock_budget_ns };
}

test "cluster: a controller wall-clock step does not produce an offset bound" {
    const epoch = 1_800_000_000_000_000_000;
    const start: ClockReading = .{
        .monotonic_before_ns = 1_000_000_000,
        .wall_ns = epoch,
        .monotonic_after_ns = 1_000_000_020,
    };
    const end: ClockReading = .{
        .monotonic_before_ns = 1_500_000_000,
        .wall_ns = epoch + 500_000_005,
        .monotonic_after_ns = 1_500_000_020,
    };

    var obj: std.json.ObjectMap = .{};
    defer obj.deinit(std.testing.allocator);
    try obj.put(std.testing.allocator, "wall_clock_ns", .{ .integer = epoch - 300_000_000 });
    const steady = readClockCheck(obj, start, end).?;
    try std.testing.expect(steady.out_of_budget);
    try std.testing.expectEqual(@as(i64, -800_000_005), steady.min_offset_ns);
    try std.testing.expectEqual(@as(i64, -300_000_000), steady.max_offset_ns);

    var stepped = end;
    stepped.wall_ns += 200_000_000;
    try std.testing.expect(readClockCheck(obj, start, stepped) == null);
    stepped.wall_ns = end.wall_ns - 200_000_000;
    try std.testing.expect(readClockCheck(obj, start, stepped) == null);
}

fn stateFromPhase(phase: runner.Phase) @FieldType(LiveEndpoint, "state") {
    return switch (phase) {
        .scheduled => .scheduled,
        .warming_up => .warming_up,
        .measuring => .measuring,
        .draining => .draining,
        .stopping => .stopping,
    };
}

pub const WorkerCtx = struct {
    allocator: std.mem.Allocator,
    zl_cfg: ZlbenchConfig,
    base_cli_cfg: cli.Config,
    endpoint: Endpoint,
    assigned_conns: usize,
    result: NodeResult,
    /// 堆分配的失败诊断（error_msg 指向它，聚合后集中释放）
    diag_buf: ?[]u8 = null,
    /// 集群统一开跑时刻（墙钟纳秒），0 表示不对齐
    start_at_ns: u64 = 0,
    completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    cancel: ?*const std.atomic.Value(bool) = null,

    observer: ?LiveObserver = null,
    live_index: usize = 0,
    selected_count: usize = 0,
    reported_stopped: bool = false,
    ssh_live: bool = false,
    clock_check: ?ClockCheck = null,
    ssh_clock_start: ?ClockReading = null,
    clock_probe_count: usize = 0,
    live_state: @FieldType(LiveEndpoint, "state") = .queued,
    sample_loss: ?timeseries.SampleLoss = null,
    local_monitor: ?saturation.Monitor = null,

    pub fn publish(self: *WorkerCtx, state: @FieldType(LiveEndpoint, "state"), sample: ?LiveInterval) void {
        self.live_state = state;
        if (self.observer) |observer| observer.publish(observer.ctx, .{
            .index = self.live_index,
            .host = self.endpoint.ssh_host,
            .bind_ip = if (self.endpoint.local) self.base_cli_cfg.bind_ip orelse "" else self.endpoint.bind_ip,
            .conns = self.assigned_conns,
            .state = state,
            .sample = sample,
            .sample_loss = self.sample_loss,
            .selected_count = self.selected_count,
            .clock_check = self.clock_check,
            .clock_status = if (self.endpoint.local) .reference else if (self.clock_check) |check| blk: {
                if (check.out_of_budget) break :blk .out_of_budget;
                break :blk if (check.min_offset_ns >= -live_clock_budget_ns and
                    check.max_offset_ns <= live_clock_budget_ns) .verified else .unverified;
            } else .unverified,
            .clock_probe_count = self.clock_probe_count,
        });
    }

    fn observeClock(self: *WorkerCtx, check: ClockCheck) void {
        self.clock_probe_count += 1;
        if (self.clock_check == null or !self.clock_check.?.out_of_budget) self.clock_check = check;
    }

    fn onSshClockSend(ctx: *anyopaque) void {
        const self: *WorkerCtx = @ptrCast(@alignCast(ctx));
        self.ssh_clock_start = ClockReading.capture();
    }

    fn onSshClockReply(ctx: *anyopaque, remote_wall_ns: u64) void {
        const end = ClockReading.capture();
        const self: *WorkerCtx = @ptrCast(@alignCast(ctx));
        const check = clockCheck(remote_wall_ns, self.ssh_clock_start, end) orelse return;
        self.observeClock(check);
        self.publish(self.live_state, null);
    }

    fn onSshClockTimeout(ctx: *anyopaque) void {
        const self: *WorkerCtx = @ptrCast(@alignCast(ctx));
        if (self.clock_check != null and self.clock_check.?.out_of_budget) return;
        self.clock_check = null;
        self.publish(self.live_state, null);
    }

    fn onLocalSample(ctx: *anyopaque, sample: runner.ProgressSample) void {
        const self: *WorkerCtx = @ptrCast(@alignCast(ctx));
        if (sample.interval_s <= 0) return;
        if (self.local_monitor) |*monitor| monitor.observe(sample.saturationSample());
        self.publish(.measuring, .{
            .t_s = sample.elapsed_s,
            .interval_s = sample.interval_s,
            .qps = @as(f64, @floatFromInt(sample.delta_requests)) / sample.interval_s,
            .errors = sample.delta_errors,
            .outcomes = sample.outcomes,
            .requests = sample.delta_requests,
            .window_start_ns = sample.window_start_ns,
            .window_end_ns = sample.window_end_ns,
            .rss_kb = if (sample.rss_kb > 0) sample.rss_kb else null,
            .fds = if (sample.fds > 0) sample.fds else null,
            .histogram = if (sample.latency_histogram) |histogram| histogram.* else null,
            .bytes = sample.delta_bytes,
            .p99_ms = @as(f64, @floatFromInt(sample.p99_ns)) / 1_000_000,
        });
    }

    fn onLocalPhase(ctx: *anyopaque, phase: runner.Phase) void {
        const self: *WorkerCtx = @ptrCast(@alignCast(ctx));
        self.publish(stateFromPhase(phase), null);
    }

    fn onSshTelemetry(ctx: *anyopaque, line: []const u8) void {
        const self: *WorkerCtx = @ptrCast(@alignCast(ctx));
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        if (parsed.value.object.get("phase")) |value| {
            if (value == .string) {
                if (std.meta.stringToEnum(runner.Phase, value.string)) |phase| {
                    self.publish(stateFromPhase(phase), null);
                }
            }
        } else if (parseLiveInterval(self.allocator, parsed.value)) |sample| {
            self.publish(.measuring, sample);
        }
    }

    pub fn cancelRequested(self: *const WorkerCtx) bool {
        return if (self.cancel) |flag| flag.load(.acquire) else false;
    }

    pub fn spawn(self: *WorkerCtx) !std.Thread {
        return std.Thread.spawn(.{}, WorkerCtx.run, .{self});
    }

    pub fn run(self: *WorkerCtx) void {
        defer self.completed.store(true, .release);
        defer self.publish(if (self.result.success) .completed else if (self.reported_stopped or self.cancelRequested()) .stopped else .failed, null);
        self.publish(.dispatching, null);

        self.result = NodeResult{
            .endpoint = self.endpoint,
            .conns = self.assigned_conns,
            .success = false,
        };

        if (self.endpoint.local) {
            var config = self.base_cli_cfg;
            self.result.endpoint.bind_ip = config.bind_ip orelse "";
            config.connections = self.assigned_conns;
            config.threads = @max(1, @min(config.threads, self.assigned_conns));
            config.start_at_ns = self.start_at_ns;
            if (self.cancel) |cancel| config.cancel_requested = cancel;
            var resolved_ip: ?[]const u8 = null;
            const url = config.url;
            if (address.parseIpLiteral(url.host, 0) == null and config.target_ip_owned == null) {
                const resolved = switch (config.dns_resolver) {
                    .posix => cli.resolveHostDual(self.allocator, url.host, config.prefer_ipv6),
                    .zlstack => cli.resolveHostZlstackDual(self.allocator, url.host, config.prefer_ipv6),
                } catch |err| {
                    self.result.error_msg = @errorName(err);
                    return;
                };
                resolved_ip = resolved.ip;
                config.target_ip = resolved.ip;
                config.is_ipv6 = resolved.family == .ipv6;
            }
            defer if (resolved_ip) |ip| self.allocator.free(ip);
            self.publish(.scheduled, null);
            const hook: ?runner.SampleHook = if (self.observer != null)
                .{ .ctx = self, .interval_s = 1, .on_sample = onLocalSample, .include_histogram = true, .on_phase = onLocalPhase }
            else
                null;
            self.local_monitor = saturation.Monitor.init(config.proto != .h3);
            var agg = runner.runEngineWithHook(self.allocator, config, true, hook) catch |err| {
                self.result.error_msg = @errorName(err);
                return;
            };
            self.local_monitor.?.applyTo(&agg);
            self.result.success = agg.valid and !agg.aborted;
            self.result.client_samples = agg.client_samples;
            self.result.client_softnet_drops = if (agg.client_samples > 0) agg.client_softnet_drops else null;
            self.result.client_cpu_pct_peak = agg.client_cpu_pct_peak;
            self.result.client_saturation = agg.client_saturation;
            self.result.remote_valid = self.result.success;
            self.result.qps = agg.qps;
            self.result.mb_s = agg.throughput_mb_s;
            self.result.p99_ms = @as(f64, @floatFromInt(agg.latency.percentile(99))) / 1_000_000;
            if (!self.result.success and self.result.error_msg == null) self.result.error_msg = agg.validity_reason;
            self.result.requests_sent = agg.requests_sent;
            self.result.requests_completed = agg.requests_completed;
            self.result.requests_failed = agg.requests_failed;
            self.result.requests_aborted_at_stop = agg.requests_aborted_at_stop;
            self.result.requests_drained_completed = agg.requests_drained_completed;
            self.result.requests_drained_failed = agg.requests_drained_failed;
            self.result.requests_drained_non_2xx = agg.requests_drained_non_2xx;
            self.result.status_2xx = agg.status_2xx;
            self.result.status_3xx = agg.status_3xx;
            self.result.status_4xx = agg.status_4xx;
            self.result.status_5xx = agg.status_5xx;
            self.result.status_other = agg.status_other;
            self.result.bytes_sent = agg.bytes_sent;
            self.result.bytes_received = agg.bytes_received;
            self.result.errors_connect = agg.errors_connect;
            self.result.errors_timeout = agg.errors_timeout;
            self.result.errors_read_write = agg.errors_read_write;
            self.result.duration_s = agg.duration_s;
            self.result.drain_duration_s = agg.drain_duration_s;
            self.result.generator = agg.generator;
            self.result.worker_cpu_ids = agg.worker_cpu_ids;
            self.result.failure_latency = agg.failure_latency;
            self.result.latency_count = agg.latency.count;
            self.result.latency_min_ns = agg.latency.min_ns;
            self.result.latency_max_ns = agg.latency.max_ns;
            self.result.latency_sum_ns = agg.latency.sum_ns;
            const sparse = self.allocator.alloc(u8, 32768) catch {
                self.result.success = false;
                self.result.remote_valid = false;
                return;
            };
            const encoded = agg.latency.writeSparseBuckets(sparse);
            self.result.latency_buckets = self.allocator.dupe(u8, encoded) catch {
                self.allocator.free(sparse);
                self.result.success = false;
                self.result.remote_valid = false;
                return;
            };
            self.allocator.free(sparse);
            return;
        }

        // fail-closed：URL 含 shell 元字符时拒绝远程执行，防止命令注入
        if (!isSafeUrlForShell(self.base_cli_cfg.raw_url)) {
            self.result.error_msg = "unsafe url rejected (shell metachar)";
            return;
        }

        // P1-5: Agent 模式——通过 HTTP RPC 分发到常驻 Agent daemon
        if (self.zl_cfg.cluster.use_agent_mode) {
            self.runViaAgent() catch |err| {
                if (self.result.error_msg == null) self.result.error_msg = @errorName(err);
            };
            return;
        }

        // SSH 模式（默认）

        const assigned_threads = @max(1, @min(self.base_cli_cfg.threads, self.assigned_conns));
        const params = RemoteParams.from(
            self.base_cli_cfg,
            self.endpoint.bind_ip,
            self.assigned_conns,
            assigned_threads,
            self.start_at_ns,
        );
        const remote_cmd = buildRemoteCommandObserved(self.allocator, params, self.zl_cfg.cluster.remote_bin, self.ssh_live) catch {
            self.result.error_msg = "remote command build failed";
            return;
        };
        defer self.allocator.free(remote_cmd);

        const res = execSsh(self.allocator, self.zl_cfg.cluster.bind_ip, self.endpoint.ssh_host, remote_cmd, .{
            .host_key_policy = self.zl_cfg.cluster.host_key_policy,
            .cancel_requested = self.cancel,
            .stderr_observer = if (self.ssh_live) .{ .ctx = self, .prefix = timeseries.telemetry_prefix, .on_line = onSshTelemetry } else null,
            .clock_observer = if (self.observer != null) .{
                .ctx = self,
                .on_send = onSshClockSend,
                .on_reply = onSshClockReply,
                .on_timeout = onSshClockTimeout,
            } else null,
        }) catch |err| {
            self.diag_buf = std.fmt.allocPrint(self.allocator, "ssh exec failed: {any}", .{err}) catch null;
            self.result.error_msg = self.diag_buf;
            return;
        };
        defer self.allocator.free(res.stdout);
        defer self.allocator.free(res.stderr);

        // 解析远端 stdout 中的 JSON 报告
        const json_start = std.mem.indexOfScalar(u8, res.stdout, '{') orelse {
            self.diag_buf = remoteDiagnostics(self.allocator, res, "远端 stdout 不含 JSON");
            self.result.error_msg = self.diag_buf;
            return;
        };
        const json_slice = res.stdout[json_start..];

        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, json_slice, .{}) catch {
            self.diag_buf = remoteDiagnostics(self.allocator, res, "远端 JSON 解析失败");
            self.result.error_msg = self.diag_buf;
            return;
        };
        defer parsed.deinit();

        self.applyReport(parsed.value);
        const clean_exit = res.term == .exited and res.term.exited == 0;
        self.result.success = clean_exit and self.result.remote_valid;
        if (!clean_exit) {
            self.diag_buf = remoteDiagnostics(self.allocator, res, "远端进程非零退出");
            self.result.error_msg = self.diag_buf;
        }
    }

    /// 把一份 run JSON 报告套用到节点结果。SSH stdout 与 Agent `status.report`
    /// 共用同一份解析，避免两条分发路径的字段集合各自演化后漂移。
    pub fn applyReport(self: *WorkerCtx, root: std.json.Value) void {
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

    fn runViaAgent(self: *WorkerCtx) !void {
        const host = self.endpoint.ssh_host;
        const port = self.zl_cfg.cluster.agent_port;
        const addresses = try lookupAgent(self.allocator, host, port);
        defer agent_socket.freeaddrinfo(addresses);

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
                        if (try self.ingestAgentPage(page.object, &sample_cursor)) {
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

    fn ingestAgentPage(self: *WorkerCtx, page: std.json.ObjectMap, cursor: *u64) !bool {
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
};

fn parseLiveInterval(allocator: std.mem.Allocator, value: std.json.Value) ?LiveInterval {
    if (value != .object) return null;
    const parsed = std.json.parseFromValue(LiveInterval, allocator, value, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    var sample = parsed.value;
    if (!std.math.isFinite(sample.t_s) or sample.t_s <= 0 or !std.math.isFinite(sample.interval_s) or sample.interval_s <= 0 or
        !std.math.isFinite(sample.qps) or sample.qps < 0 or !std.math.isFinite(sample.p99_ms) or sample.p99_ms < 0) return null;
    sample.histogram = readLiveHistogram(allocator, value.object.get("latency_histogram"));
    if (sample.rss_kb == 0) sample.rss_kb = null;
    if (sample.fds == 0) sample.fds = null;
    return sample;
}

fn readLiveHistogram(allocator: std.mem.Allocator, encoded: ?std.json.Value) ?metrics.LatencyHistogram {
    const value = encoded orelse return null;
    const Wire = struct { version: u32, count: u64, max_ns: u64, buckets: []const u8 };
    const parsed = std.json.parseFromValue(Wire, allocator, value, .{}) catch return null;
    defer parsed.deinit();
    const wire = parsed.value;
    if (wire.version != 1 or wire.count > std.math.maxInt(i64) or wire.max_ns > std.math.maxInt(i64)) return null;
    var histogram: metrics.LatencyHistogram = .{ .count = wire.count, .max_ns = wire.max_ns };
    histogram.loadSparseBuckets(wire.buckets) catch return null;
    var total: u128 = 0;
    for (histogram.buckets) |count| total += count;
    return if (total == wire.count) histogram else null;
}

fn readWorkerCpuIds(allocator: std.mem.Allocator, value: std.json.Value, threads: usize) ?[]?u16 {
    if (value != .array or value.array.items.len != threads) return null;
    const parsed = std.json.parseFromValue([]?u16, allocator, value, .{}) catch return null;
    defer parsed.deinit();
    return allocator.dupe(?u16, parsed.value) catch null;
}

fn readFailureHistogram(allocator: std.mem.Allocator, stats: ?std.json.Value, buckets: ?std.json.Value) ?metrics.LatencyHistogram {
    const stats_value = stats orelse return null;
    const buckets_value = buckets orelse return null;
    if (buckets_value != .string) return null;
    const Wire = struct { count: u64, sum_ns: u128, min_ns: u64, max_ns: u64 };
    const parsed = std.json.parseFromValue(Wire, allocator, stats_value, .{}) catch return null;
    defer parsed.deinit();
    const wire = parsed.value;
    if (wire.min_ns > wire.max_ns or
        wire.sum_ns < @as(u128, wire.min_ns) * wire.count or
        wire.sum_ns > @as(u128, wire.max_ns) * wire.count)
    {
        return null;
    }
    var histogram = metrics.LatencyHistogram{
        .count = wire.count,
        .min_ns = wire.min_ns,
        .max_ns = wire.max_ns,
        .sum_ns = wire.sum_ns,
    };
    histogram.loadSparseBuckets(buckets_value.string) catch return null;
    var total: u128 = 0;
    for (histogram.buckets) |count| total += count;
    return if (total == wire.count) histogram else null;
}

pub fn mergeFailureHistogram(dest: *metrics.LatencyHistogram, node: *const NodeResult) bool {
    const histogram = if (node.failure_latency) |*value| value else return false;
    if (histogram.count != node.requests_failed) return false;
    dest.merge(histogram);
    return true;
}

const agent_socket = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("netdb.h");
    @cInclude("unistd.h");
    @cInclude("errno.h");
});

const AgentHttpResponse = struct {
    code: u16,
    body: []const u8,
};

fn lookupAgent(allocator: std.mem.Allocator, host: []const u8, port: u16) !*agent_socket.addrinfo {
    const host_z = try allocator.dupeZ(u8, host);
    defer allocator.free(host_z);
    var port_buf: [16]u8 = undefined;
    const port_str = try std.fmt.bufPrintZ(&port_buf, "{d}", .{port});
    var hints = std.mem.zeroes(agent_socket.addrinfo);
    hints.ai_family = agent_socket.AF_UNSPEC;
    hints.ai_socktype = agent_socket.SOCK_STREAM;
    var addr_list: ?*agent_socket.addrinfo = null;
    if (agent_socket.getaddrinfo(host_z.ptr, port_str.ptr, &hints, &addr_list) != 0) return error.AgentLookupFailed;
    return addr_list orelse error.AgentLookupFailed;
}

pub const EndpointProbe = struct {
    reachable: bool = true,
    free_slots: ?u64 = null,
    source_present: ?bool = null,
    error_reason: ?[]const u8 = null,
};

pub fn probeEndpoint(allocator: std.mem.Allocator, cfg: *const config_mod.ClusterConfig, endpoint: Endpoint) !EndpointProbe {
    if (endpoint.local) return .{};
    if (!cfg.use_agent_mode) {
        const result = try execSsh(allocator, cfg.bind_ip, endpoint.ssh_host, "ip -o addr show", .{
            .host_key_policy = cfg.host_key_policy,
            .timeout_s = 4,
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) return error.SshProbeFailed;
        return .{ .source_present = if (endpoint.bind_ip.len > 0) hasAddress(result.stdout, endpoint.bind_ip) else null };
    }

    const addresses = try lookupAgent(allocator, endpoint.ssh_host, cfg.agent_port);
    defer agent_socket.freeaddrinfo(addresses);
    var buf: [2048]u8 = undefined;
    const reply = try sendAgentRpc(addresses, "GET /agent/v1/health HTTP/1.1\r\nHost: zlbench-agent\r\nConnection: close\r\n\r\n", &buf);
    if (reply.code != 200) return error.AgentHealthFailed;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, reply.body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.AgentHealthFailed;
    const fields = parsed.value.object;
    var result: EndpointProbe = .{};
    if (fields.get("max_tasks")) |max| {
        const busy = fields.get("busy_tasks") orelse return error.AgentHealthFailed;
        if (max != .integer or busy != .integer or max.integer < 0 or busy.integer < 0) return error.AgentHealthFailed;
        result.free_slots = @intCast(max.integer -| @min(max.integer, busy.integer));
    }
    if (endpoint.bind_ip.len > 0) {
        result.source_present = probeAgentSource(allocator, addresses, endpoint.bind_ip, &buf) catch |err| {
            result.error_reason = @errorName(err);
            return result;
        };
    }
    return result;
}

fn probeAgentSource(allocator: std.mem.Allocator, addresses: *agent_socket.addrinfo, source: []const u8, buf: []u8) !?bool {
    if (std.mem.indexOfScalar(u8, source, 0) != null or address.parseBindLiteral(source) == null) return error.InvalidSourceIp;
    const token = if (std.c.getenv("ZLBENCH_API_TOKEN")) |p| std.mem.span(p) else "";
    if (std.mem.indexOfAny(u8, token, "\r\n") != null) return error.InvalidAgentToken;
    const auth = if (token.len > 0) try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}\r\n", .{token}) else "";
    defer if (auth.len > 0) allocator.free(auth);
    const request = try std.fmt.allocPrint(allocator, "POST /agent/v1/probe/source HTTP/1.1\r\nHost: zlbench-agent\r\n{s}Content-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ auth, source.len, source });
    defer allocator.free(request);
    const reply = try sendAgentRpc(addresses, request, buf);
    if (reply.code == 404) return null;
    if (reply.code == 401) return error.AgentProbeUnauthorized;
    if (reply.code != 200) return error.AgentSourceProbeFailed;
    const parsed = try std.json.parseFromSlice(struct { source_present: bool }, allocator, reply.body, .{});
    defer parsed.deinit();
    return parsed.value.source_present;
}

fn sendAgentRpc(addresses: *agent_socket.addrinfo, req: []const u8, buf: []u8) !AgentHttpResponse {
    var next: ?*agent_socket.addrinfo = addresses;
    while (next) |ai| : (next = ai.ai_next) {
        const fd = agent_socket.socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol);
        if (fd < 0) continue;
        defer _ = agent_socket.close(fd);
        const tv = agent_socket.struct_timeval{ .tv_sec = 2, .tv_usec = 0 };
        _ = agent_socket.setsockopt(fd, agent_socket.SOL_SOCKET, agent_socket.SO_RCVTIMEO, &tv, @sizeOf(agent_socket.struct_timeval));
        _ = agent_socket.setsockopt(fd, agent_socket.SOL_SOCKET, agent_socket.SO_SNDTIMEO, &tv, @sizeOf(agent_socket.struct_timeval));
        if (agent_socket.connect(fd, ai.ai_addr, ai.ai_addrlen) != 0) continue;

        var sent: usize = 0;
        while (sent < req.len) {
            const n = agent_socket.send(fd, req[sent..].ptr, req.len - sent, agent_socket.MSG_NOSIGNAL);
            if (n < 0 and std.c._errno().* == agent_socket.EINTR) continue;
            if (n <= 0) return error.AgentSendFailed;
            sent += @intCast(n);
        }

        const data = try http_request.readResponse(fd, buf);
        const line_end = std.mem.indexOf(u8, data, "\r\n") orelse return error.InvalidAgentHttpResponse;
        var line = std.mem.splitScalar(u8, data[0..line_end], ' ');
        const version = line.next() orelse return error.InvalidAgentHttpResponse;
        if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0"))
            return error.InvalidAgentHttpResponse;
        const code = try std.fmt.parseInt(u16, line.next() orelse return error.InvalidAgentHttpResponse, 10);
        const body_start = std.mem.indexOf(u8, data, "\r\n\r\n") orelse return error.InvalidAgentHttpResponse;
        return .{ .code = code, .body = data[body_start + 4 ..] };
    }
    return error.AgentConnectFailed;
}

pub fn agentBuildMatches(object: std.json.ObjectMap) bool {
    const sha = object.get("git_sha") orelse return false;
    return sha == .string and std.mem.eql(u8, sha.string, build_options.git_sha);
}

fn agentTaskId(object: std.json.ObjectMap) ?u64 {
    const id = object.get("task_id") orelse return null;
    return if (id == .integer and id.integer > 0) @intCast(id.integer) else null;
}

fn acceptedTaskId(allocator: std.mem.Allocator, body: []const u8) !u64 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.MissingAgentTaskId;
    return agentTaskId(parsed.value.object) orelse error.MissingAgentTaskId;
}

test "cluster: dispatch task ID must be a positive integer" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(u64, 42), try acceptedTaskId(allocator, "{\"task_id\":42}"));
    for ([_][]const u8{ "{}", "{\"task_id\":0}", "{\"task_id\":-1}", "{\"task_id\":\"42\"}" }) |body| {
        try std.testing.expectError(error.MissingAgentTaskId, acceptedTaskId(allocator, body));
    }
}

fn readRemoteNumber(object: std.json.ObjectMap, key: []const u8) ?f64 {
    const value = object.get(key) orelse return null;
    const number: f64 = switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        else => return null,
    };
    return if (std.math.isFinite(number) and number >= 0) number else null;
}

/// Missing or malformed remote validity and telemetry cannot establish a valid sample.
fn applyRemoteClientMetrics(result: *NodeResult, root: std.json.Value) void {
    result.remote_valid = false;
    result.client_saturation = "unknown";
    if (root != .object) return;
    for ([_][]const u8{ "requests_drained_completed", "requests_drained_failed", "requests_drained_non_2xx" }) |field| {
        const value = root.object.get(field) orelse return;
        if (value != .integer or value.integer < 0) return;
    }
    const drain_duration = root.object.get("drain_duration_s") orelse return;
    if (drain_duration == .float) {
        if (!std.math.isFinite(drain_duration.float) or drain_duration.float < 0) return;
    } else if (drain_duration != .integer or drain_duration.integer < 0) return;
    var has_samples = false;
    var has_cpu = false;
    var has_saturation = false;
    if (root.object.get("client_samples")) |v| {
        if (v == .integer and v.integer > 0) {
            result.client_samples = @intCast(v.integer);
            has_samples = true;
        }
    }
    if (root.object.get("client_cpu_pct_peak")) |v| {
        if (v == .float and std.math.isFinite(v.float) and v.float >= 0) {
            result.client_cpu_pct_peak = v.float;
            has_cpu = true;
        }
        if (v == .integer and v.integer >= 0) {
            result.client_cpu_pct_peak = @floatFromInt(v.integer);
            has_cpu = true;
        }
    }
    if (root.object.get("client_saturation")) |v| {
        if (v == .string) {
            if (std.mem.eql(u8, v.string, "none")) {
                result.client_saturation = "none";
                has_saturation = true;
            } else if (std.mem.eql(u8, v.string, "critical")) {
                result.client_saturation = "critical";
                has_saturation = true;
            } else if (std.mem.eql(u8, v.string, "warning")) {
                result.client_saturation = "warning";
                has_saturation = true;
            }
        }
    }
    if (root.object.get("valid")) |v| {
        if (v == .bool) result.remote_valid = v.bool and has_samples and has_cpu and has_saturation;
    }
}

pub fn addRemoteClientMetrics(agg: *metrics.AggregatedMetrics, result: *const NodeResult) void {
    agg.client_samples +|= result.client_samples;
    agg.client_softnet_drops +|= result.client_softnet_drops orelse 0;
    agg.client_cpu_pct_peak = @max(agg.client_cpu_pct_peak, result.client_cpu_pct_peak);
    if (std.mem.eql(u8, result.client_saturation, "critical")) {
        agg.client_saturation = "critical";
    } else if (std.mem.eql(u8, result.client_saturation, "warning") and
        !std.mem.eql(u8, agg.client_saturation, "critical"))
    {
        agg.client_saturation = "warning";
    }
}

pub fn startNodeWorkers(
    contexts: []WorkerCtx,
    threads: []std.Thread,
    cancel: *std.atomic.Value(bool),
    started: *usize,
    comptime spawn: fn (*WorkerCtx) anyerror!std.Thread,
) !void {
    errdefer {
        cancel.store(true, .release);
        for (threads[0..started.*]) |thread| thread.join();
    }
    for (contexts, threads) |*ctx, *thread| {
        thread.* = try spawn(ctx);
        started.* += 1;
    }
}

test "cluster: partial startup cancels and joins already running workers" {
    const fixture = struct {
        fn spawn(ctx: *WorkerCtx) !std.Thread {
            if (ctx.assigned_conns == 2) return error.SimulatedSpawnFailure;
            return std.Thread.spawn(.{}, run, .{ctx});
        }

        fn run(ctx: *WorkerCtx) void {
            while (!ctx.cancelRequested()) time.sleepNs(1_000_000);
            ctx.completed.store(true, .release);
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    var contexts = [_]WorkerCtx{
        .{
            .allocator = std.testing.allocator,
            .zl_cfg = undefined,
            .base_cli_cfg = undefined,
            .endpoint = undefined,
            .assigned_conns = 1,
            .result = undefined,
            .cancel = &cancel,
        },
        .{
            .allocator = std.testing.allocator,
            .zl_cfg = undefined,
            .base_cli_cfg = undefined,
            .endpoint = undefined,
            .assigned_conns = 2,
            .result = undefined,
            .cancel = &cancel,
        },
    };
    var threads: [2]std.Thread = undefined;
    var started: usize = 0;
    try std.testing.expectError(error.SimulatedSpawnFailure, startNodeWorkers(&contexts, &threads, &cancel, &started, fixture.spawn));
    try std.testing.expectEqual(@as(usize, 1), started);
    try std.testing.expect(contexts[0].completed.load(.acquire));
    try std.testing.expect(!contexts[1].completed.load(.acquire));
}

test "cluster: remote client diagnostics are copied and remote invalidity remains fail-closed" {
    const a = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"valid\":false,\"client_samples\":12,\"client_cpu_pct_peak\":399.2,\"client_saturation\":\"critical\",\"drain_duration_s\":0,\"requests_drained_completed\":0,\"requests_drained_failed\":0,\"requests_drained_non_2xx\":0}", .{});
    defer parsed.deinit();

    var result = NodeResult{
        .endpoint = .{ .ssh_host = "192.0.2.1", .bind_ip = "192.0.2.1" },
        .conns = 1,
        .success = false,
    };
    applyRemoteClientMetrics(&result, parsed.value);
    try std.testing.expectEqual(@as(u64, 12), result.client_samples);
    try std.testing.expectApproxEqAbs(@as(f64, 399.2), result.client_cpu_pct_peak, 0.001);
    try std.testing.expectEqualStrings("critical", result.client_saturation);
    try std.testing.expect(!result.remote_valid);

    var legacy = try std.json.parseFromSlice(std.json.Value, a, "{\"valid\":true}", .{});
    defer legacy.deinit();
    var legacy_result = NodeResult{
        .endpoint = .{ .ssh_host = "192.0.2.2", .bind_ip = "192.0.2.2" },
        .conns = 1,
        .success = false,
    };
    applyRemoteClientMetrics(&legacy_result, legacy.value);
    try std.testing.expectEqual(@as(u64, 0), legacy_result.client_samples);
    try std.testing.expectEqual(@as(f64, 0), legacy_result.client_cpu_pct_peak);
    try std.testing.expect(!legacy_result.remote_valid);
    try std.testing.expectEqualStrings("unknown", legacy_result.client_saturation);

    var complete = try std.json.parseFromSlice(std.json.Value, a, "{\"valid\":true,\"client_samples\":2,\"client_cpu_pct_peak\":4,\"client_saturation\":\"none\",\"drain_duration_s\":0,\"requests_drained_completed\":0,\"requests_drained_failed\":0,\"requests_drained_non_2xx\":0}", .{});
    defer complete.deinit();
    applyRemoteClientMetrics(&legacy_result, complete.value);
    try std.testing.expect(legacy_result.remote_valid);
    try std.testing.expectEqualStrings("none", legacy_result.client_saturation);
}

test "cluster: remote drain terminals propagate and missing fields fail closed" {
    const a = std.testing.allocator;
    var ctx = WorkerCtx{
        .allocator = a,
        .zl_cfg = undefined,
        .base_cli_cfg = undefined,
        .endpoint = .{ .ssh_host = "127.0.0.1", .bind_ip = "127.0.0.1" },
        .assigned_conns = 1,
        .start_at_ns = 0,
        .result = .{ .endpoint = .{ .ssh_host = "127.0.0.1", .bind_ip = "127.0.0.1" }, .conns = 1, .success = false },
    };
    var report_json = try std.json.parseFromSlice(std.json.Value, a, "{\"valid\":true,\"client_samples\":1,\"client_cpu_pct_peak\":2,\"client_saturation\":\"none\",\"drain_duration_s\":0.25,\"requests_sent\":2,\"requests_drained_completed\":1,\"requests_drained_failed\":1,\"requests_drained_non_2xx\":1}", .{});
    defer report_json.deinit();
    ctx.applyReport(report_json.value);
    try std.testing.expect(ctx.result.remote_valid);
    try std.testing.expectEqual(@as(u64, 1), ctx.result.requests_drained_completed);
    try std.testing.expectEqual(@as(u64, 1), ctx.result.requests_drained_failed);
    try std.testing.expectEqual(@as(u64, 1), ctx.result.requests_drained_non_2xx);
    try std.testing.expectEqual(@as(f64, 0.25), ctx.result.drain_duration_s);
    var old_json = try std.json.parseFromSlice(std.json.Value, a, "{\"valid\":true,\"client_samples\":1,\"client_cpu_pct_peak\":2,\"client_saturation\":\"none\"}", .{});
    defer old_json.deinit();
    ctx.applyReport(old_json.value);
    try std.testing.expect(!ctx.result.remote_valid);
}

test "cluster: tolerated window failures merge local and remote latency samples" {
    const allocator = std.testing.allocator;
    const endpoint = Endpoint{ .ssh_host = "127.0.0.1", .bind_ip = "127.0.0.1" };
    var ctx = WorkerCtx{
        .allocator = allocator,
        .zl_cfg = undefined,
        .base_cli_cfg = undefined,
        .endpoint = endpoint,
        .assigned_conns = 1,
        .result = .{ .endpoint = endpoint, .conns = 1, .success = true },
    };
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"requests_failed":1,"failed_latency_stats":{"count":1,"sum_ns":50000,"min_ns":50000,"max_ns":50000},
        \\"failed_latency_buckets":"0:1"}
    , .{});
    defer parsed.deinit();
    ctx.applyReport(parsed.value);

    var local = NodeResult{ .endpoint = endpoint, .conns = 1, .success = true, .requests_failed = 1 };
    local.failure_latency.?.record(200_000);
    var agg = metrics.AggregatedMetrics{
        .requests_sent = 3,
        .requests_completed = 1,
        .status_2xx = 1,
        .requests_failed = 2,
        .duration_s = 1,
    };
    agg.latency.record(100_000);
    try std.testing.expect(mergeFailureHistogram(&agg.failure_latency, &ctx.result));
    try std.testing.expect(mergeFailureHistogram(&agg.failure_latency, &local));
    agg.finalize(true);
    try std.testing.expect(agg.valid);
    try std.testing.expectEqual(@as(u128, 250_000), agg.failure_latency.sum_ns);
    try std.testing.expectEqual(@as(u64, 2), agg.failure_latency.bucketTotal());
    agg.finalize(false);
    try std.testing.expectEqualStrings("request_or_transport_errors", agg.validity_reason);
}

test "cluster: failed histogram must match the node's reported failures" {
    const allocator = std.testing.allocator;
    const endpoint = Endpoint{ .ssh_host = "127.0.0.1", .bind_ip = "127.0.0.1" };
    var node = NodeResult{ .endpoint = endpoint, .conns = 1, .success = true };
    var merged = metrics.LatencyHistogram{};
    try std.testing.expect(mergeFailureHistogram(&merged, &node));
    node.requests_failed = 1;
    try std.testing.expect(!mergeFailureHistogram(&merged, &node));
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"stats":{"count":1,"sum_ns":50000,"min_ns":50000,"max_ns":50000},"buckets":"0:2"}
    , .{});
    defer parsed.deinit();
    node.failure_latency = readFailureHistogram(allocator, parsed.value.object.get("stats"), parsed.value.object.get("buckets"));
    try std.testing.expect(node.failure_latency == null);
    try std.testing.expect(!mergeFailureHistogram(&merged, &node));
}

test "cluster: distributed client diagnostics sum samples and keep the worst process peak" {
    var agg = metrics.AggregatedMetrics{};
    const first = NodeResult{
        .endpoint = .{ .ssh_host = "192.0.2.1", .bind_ip = "192.0.2.1" },
        .conns = 25,
        .success = true,
        .client_samples = 10,
        .client_cpu_pct_peak = 220.0,
        .client_saturation = "warning",
    };
    const second = NodeResult{
        .endpoint = .{ .ssh_host = "192.0.2.2", .bind_ip = "192.0.2.2" },
        .conns = 25,
        .success = true,
        .client_samples = 10,
        .client_cpu_pct_peak = 399.0,
        .client_saturation = "critical",
    };
    addRemoteClientMetrics(&agg, &first);
    addRemoteClientMetrics(&agg, &second);
    try std.testing.expectEqual(@as(u64, 20), agg.client_samples);
    try std.testing.expectEqual(@as(f64, 399.0), agg.client_cpu_pct_peak);
    try std.testing.expectEqualStrings("critical", agg.client_saturation);
}
