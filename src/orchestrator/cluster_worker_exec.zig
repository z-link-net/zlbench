//! 集群节点 worker 执行体：本地引擎与 SSH/Agent 两条路径。
//!
//! 从 cluster_worker.zig 拆出（worker 执行职责）。cluster_worker 保留为
//! 稳定门面，重导出 WorkerCtx 与探测/结果/启动 API。

const std = @import("std");
const cli = @import("../cli.zig");
const time = @import("../stats/time.zig");
const config_mod = @import("../config/config.zig");
const ZlbenchConfig = config_mod.ZlbenchConfig;
const Endpoint = config_mod.Endpoint;
const address = @import("../proto/address.zig");
const build_options = @import("build_options");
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
const cluster_types = @import("cluster_types.zig");
const NodeResult = cluster_types.NodeResult;
const LiveObserver = cluster_types.LiveObserver;
const LiveInterval = cluster_types.LiveInterval;
const live_clock_budget_ns = cluster_types.live_clock_budget_ns;
const ClockCheck = cluster_types.ClockCheck;
const LiveEndpoint = cluster_types.LiveEndpoint;
const cluster_result = @import("cluster_result.zig");
const ClockReading = cluster_result.ClockReading;
const clockCheck = cluster_result.clockCheck;
const stateFromPhase = cluster_result.stateFromPhase;
const parseLiveInterval = cluster_result.parseLiveInterval;
const cluster_live = @import("cluster_live.zig");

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

    /// 记录一次时钟探测，并保留预算外的那一次作为对外状态。
    pub fn observeClock(self: *WorkerCtx, check: ClockCheck) void {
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
            self.runLocal();
            return;
        }

        // fail-closed：URL 含 shell 元字符时拒绝远程执行，防止命令注入
        if (!isSafeUrlForShell(self.base_cli_cfg.raw_url)) {
            self.result.error_msg = "unsafe url rejected (shell metachar)";
            return;
        }

        // P1-5: Agent 模式——通过 HTTP RPC 分发到常驻 Agent daemon
        if (self.zl_cfg.cluster.use_agent_mode) {
            cluster_live.runViaAgent(self) catch |err| {
                if (self.result.error_msg == null) self.result.error_msg = @errorName(err);
            };
            return;
        }

        self.runSsh();
    }

    fn runLocal(self: *WorkerCtx) void {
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

    fn runSsh(self: *WorkerCtx) void {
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
    pub fn applyReport(self: *WorkerCtx, root: std.json.Value) void {
        cluster_live.applyReport(self, root);
    }
};
