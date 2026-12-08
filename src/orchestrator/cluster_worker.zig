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
const cluster_result = @import("cluster_result.zig");
pub const ClockReading = cluster_result.ClockReading;
pub const readClockCheck = cluster_result.readClockCheck;
const clockCheck = cluster_result.clockCheck;
const stateFromPhase = cluster_result.stateFromPhase;
const parseLiveInterval = cluster_result.parseLiveInterval;
const readLiveHistogram = cluster_result.readLiveHistogram;
const readWorkerCpuIds = cluster_result.readWorkerCpuIds;
const readFailureHistogram = cluster_result.readFailureHistogram;
pub const mergeFailureHistogram = cluster_result.mergeFailureHistogram;
const cluster_agent = @import("cluster_agent.zig");
const cluster_live = @import("cluster_live.zig");
const cluster_start = @import("cluster_start.zig");
const cluster_worker_exec = @import("cluster_worker_exec.zig");
pub const WorkerCtx = cluster_worker_exec.WorkerCtx;
pub const startNodeWorkers = cluster_start.startNodeWorkers;
const lookupAgent = cluster_agent.lookupAgent;
const sendAgentRpc = cluster_agent.sendAgentRpc;
const readRemoteNumber = cluster_agent.readRemoteNumber;
const applyRemoteClientMetrics = cluster_agent.applyRemoteClientMetrics;
const acceptedTaskId = cluster_agent.acceptedTaskId;
const agentTaskId = cluster_agent.agentTaskId;
pub const EndpointProbe = cluster_agent.EndpointProbe;
pub const probeEndpoint = cluster_agent.probeEndpoint;
pub const agentBuildMatches = cluster_agent.agentBuildMatches;
pub const addRemoteClientMetrics = cluster_agent.addRemoteClientMetrics;
const NodeResult = cluster_types.NodeResult;
const LiveInterval = cluster_types.LiveInterval;
const live_clock_budget_ns = cluster_types.live_clock_budget_ns;
const ClockCheck = cluster_types.ClockCheck;
const LiveEndpoint = cluster_types.LiveEndpoint;
const LiveObserver = cluster_types.LiveObserver;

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
