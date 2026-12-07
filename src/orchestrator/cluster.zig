const std = @import("std");
pub const cli = @import("../cli.zig");
pub const metrics = @import("../stats/metrics.zig");
pub const time = @import("../stats/time.zig");
pub const ddsketch = @import("../stats/ddsketch.zig");
pub const config_mod = @import("../config/config.zig");
pub const address = @import("../proto/address.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;
pub const Endpoint = config_mod.Endpoint;
const build_options = @import("build_options");
const http_request = @import("../proto/http_request.zig");
const remote_exec = @import("remote_exec.zig");
const timeseries = @import("../report/timeseries.zig");
const signals = @import("../signals.zig");
const runner = @import("../scenarios/runner.zig");
const saturation = @import("../stats/saturation.zig");

const cluster_deploy = @import("cluster_deploy.zig");
const hasAddress = cluster_deploy.hasAddress;
const parseSha256Hex = cluster_deploy.parseSha256Hex;
pub const nodesDescription = cluster_deploy.nodesDescription;
pub const runClusterStatus = cluster_deploy.runClusterStatus;
pub const runClusterDeploy = cluster_deploy.runClusterDeploy;

/// URL 字符白名单校验（fail-closed）：只允许 URL 安全字符，杜绝 shell 元字符
/// （单引号可逃逸 '{s}' 包裹、$ ` ; | & 等）注入远端命令。
/// 传输/引号/诊断原语统一收口到 remote_exec（评审 P2-13）：cluster 与 capacity
/// 共用同一实现，避免"某条分发路径自己忘了转义/丢了 stderr"。此处保留原名做兼容转发。
const cluster_types = @import("cluster_types.zig");
pub const NodeResult = cluster_types.NodeResult;
pub const LiveInterval = cluster_types.LiveInterval;
pub const live_clock_budget_ns = cluster_types.live_clock_budget_ns;
pub const ClockCheck = cluster_types.ClockCheck;
pub const LiveEndpoint = cluster_types.LiveEndpoint;
pub const LiveObserver = cluster_types.LiveObserver;

pub const isSafeUrlForShell = remote_exec.isSafeUrlForShell;
pub const SshOpts = remote_exec.SshOpts;
pub const execSsh = remote_exec.execSsh;
const normalizeHostKeyPolicy = remote_exec.normalizeHostKeyPolicy;
const remoteDiagnostics = remote_exec.diagnostics;
const Argv = remote_exec.Argv;
const CommandSpec = remote_exec.CommandSpec;
const renderCommand = remote_exec.renderCommand;

const remote_args = @import("remote_args.zig");
const RemoteParams = remote_args.RemoteParams;
pub const appendNum = remote_args.appendNum;
pub const appendShellArg = remote_exec.appendShellArg;
const appendJsonString = remote_args.appendJsonString;
const appendJsonArg = remote_args.appendJsonArg;
const buildRemoteCommand = remote_args.buildRemoteCommand;
const buildRemoteCommandObserved = remote_args.buildRemoteCommandObserved;
const buildAgentBody = remote_args.buildAgentBody;
const buildAgentBodyObserved = remote_args.buildAgentBodyObserved;
const NODE_TIMEOUT_GRACE_S = remote_args.NODE_TIMEOUT_GRACE_S;

/// 从 `zlbench version --json` 输出提取 git_sha（dupe 出所有权）；缺失/非法一律报错（fail-closed）。
/// 独立成纯函数是为了可单测——旧二进制不支持该子命令时这里必须给 error 而不是 null 语义混淆。
/// 容忍 JSON 前后有 MOTD/换行垃圾：取首个 '{' 到末个 '}' 的包络。
fn parseRemoteBuildSha(allocator: std.mem.Allocator, json_text: []const u8) ![]u8 {
    const parsed = try parseRemoteVersion(allocator, json_text);
    defer parsed.deinit();
    const v = parsed.value.object.get("git_sha") orelse return error.NoShaField;
    if (v != .string or v.string.len == 0) return error.NoShaField;
    return allocator.dupe(u8, v.string);
}

fn parseRemoteVersion(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return error.NoJson;
    const end = std.mem.lastIndexOfScalar(u8, text, '}') orelse return error.NoJson;
    if (end < start) return error.NoJson;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text[start .. end + 1], .{}) catch return error.BadJson;
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.BadJson;
    return parsed;
}

var sha_gate_passed = std.atomic.Value(bool).init(false);

/// 分发前构建一致性门（fail-closed）。
/// 教训（2026-10-26）：远端旧二进制与控制机版本字符串相同（v0.5.0）却拒绝 --start-at-ns，
/// cluster status 显示 READY，分发整场 FAIL 且无原因——版本字符串不可信，唯一可信标识是构建 sha。
/// 按 ssh_host 去重探测；进程级记忆，ladder/soak 每步分发不重复付 ssh 开销。
const RemoteProbe = struct {
    telemetry: bool = false,
    clock: ?ClockCheck = null,
};

fn verifyRemoteBuilds(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, endpoints: []const Endpoint, config: cli.Config, probes: ?[]RemoteProbe) !void {
    if (zl_cfg.cluster.use_agent_mode) return;
    const local_sha = build_options.git_sha;
    // In long-running WebUI mode (probes != null), always re-verify SHA since we
    // already SSH to collect clock/telemetry probes; only cache across CLI steps.
    const check_sha = zl_cfg.cluster.sha_check and !std.mem.eql(u8, local_sha, "unknown") and
        !(probes == null and config.selected_nodes == null and sha_gate_passed.load(.acquire));
    if (!check_sha and probes == null) return;
    var mismatch = false;
    for (endpoints, 0..) |ep, idx| {
        if (jobCanceled(config)) return error.Canceled;
        if (ep.local) continue;
        for (endpoints[0..idx], 0..) |prior, prior_idx| {
            if (prior.local or !std.mem.eql(u8, prior.ssh_host, ep.ssh_host)) continue;
            if (probes) |found| found[idx] = found[prior_idx];
            break;
        } else {
            try probeRemoteVersion(allocator, zl_cfg, ep, config, check_sha, if (probes) |found| &found[idx] else null, &mismatch);
        }
    }
    if (mismatch) return error.RemoteBuildMismatch;
    if (check_sha and probes == null and config.selected_nodes == null) sha_gate_passed.store(true, .release);
}

fn probeRemoteVersion(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, ep: Endpoint, config: cli.Config, check_sha: bool, probe: ?*RemoteProbe, mismatch: *bool) !void {
    var cmd: std.ArrayListUnmanaged(u8) = .empty;
    defer cmd.deinit(allocator);
    try cmd.appendSlice(allocator, "timeout 15 ");
    try appendShellArg(&cmd, allocator, zl_cfg.cluster.remote_bin);
    try cmd.appendSlice(allocator, " version --json");
    const started = if (probe != null) ClockReading.capture() else null;
    const res = execSsh(allocator, zl_cfg.cluster.bind_ip, ep.ssh_host, cmd.items, .{
        .host_key_policy = zl_cfg.cluster.host_key_policy,
        .cancel_requested = config.cancel_requested,
    }) catch {
        if (jobCanceled(config)) return error.Canceled;
        if (check_sha) {
            std.debug.print("Remote version probe failed for {s}\n", .{ep.ssh_host});
            mismatch.* = true;
        }
        return;
    };
    const ended = if (probe != null) ClockReading.capture() else null;
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        if (check_sha) {
            std.debug.print("Remote version exited unsuccessfully for {s}\n", .{ep.ssh_host});
            mismatch.* = true;
        }
        return;
    }
    const version = parseRemoteVersion(allocator, res.stdout) catch {
        if (check_sha) {
            std.debug.print("Remote version JSON unavailable for {s}\n", .{ep.ssh_host});
            mismatch.* = true;
        }
        return;
    };
    defer version.deinit();
    if (check_sha and !agentBuildMatches(version.value.object)) {
        std.debug.print("Remote build does not match for {s}\n", .{ep.ssh_host});
        mismatch.* = true;
    }
    if (probe) |found| {
        found.clock = readClockCheck(version.value.object, started, ended);
        const value = version.value.object.get("ssh_live_telemetry") orelse return;
        found.telemetry = value == .integer and value.integer == 1;
    }
}

const cluster_worker = @import("cluster_worker.zig");
pub const EndpointProbe = cluster_worker.EndpointProbe;
pub const probeEndpoint = cluster_worker.probeEndpoint;
const WorkerCtx = cluster_worker.WorkerCtx;
const ClockReading = cluster_worker.ClockReading;
const readClockCheck = cluster_worker.readClockCheck;
const agentBuildMatches = cluster_worker.agentBuildMatches;
const addRemoteClientMetrics = cluster_worker.addRemoteClientMetrics;
const mergeFailureHistogram = cluster_worker.mergeFailureHistogram;
const startNodeWorkers = cluster_worker.startNodeWorkers;

fn jobCanceled(config: cli.Config) bool {
    return signals.requested() or if (config.cancel_requested) |flag| flag.load(.acquire) else false;
}

/// 跨集群多节点分布式发压协调器
pub fn runDistributed(
    allocator: std.mem.Allocator,
    zl_cfg: ZlbenchConfig,
    base_cli_cfg: cli.Config,
    quiet: bool,
    /// true 时把每 endpoint 明细挂到 agg.per_node（堆），调用方必须 freeReportDetails；
    /// 默认 false：ladder/soak/adaptive/capacity 的子聚合不需要节点级明细，避免泄漏面。
    collect_per_node: bool,
) !metrics.AggregatedMetrics {
    return runDistributedObserved(allocator, zl_cfg, base_cli_cfg, quiet, collect_per_node, null);
}

fn endpointRate(total: u32, count: usize, index: usize) !u32 {
    if (total < count) return error.GlobalRateBelowEndpointCount;
    return @intCast(total / count + @intFromBool(index < total % count));
}

test "cluster: global rate is conserved across selected endpoints" {
    var allocated: u32 = 0;
    for (0..6) |i| {
        const rate = try endpointRate(61, 6, i);
        try std.testing.expectEqual(@as(u32, if (i == 0) 11 else 10), rate);
        allocated += rate;
    }
    try std.testing.expectEqual(@as(u32, 61), allocated);
    try std.testing.expectError(error.GlobalRateBelowEndpointCount, endpointRate(5, 6, 0));
}

pub fn runDistributedObserved(
    allocator: std.mem.Allocator,
    zl_cfg: ZlbenchConfig,
    base_cli_cfg: cli.Config,
    quiet: bool,
    collect_per_node: bool,
    observer: ?LiveObserver,
) !metrics.AggregatedMetrics {
    const endpoints = try zl_cfg.cluster.getEndpointsFiltered(allocator, base_cli_cfg.selected_nodes);
    defer allocator.free(endpoints);

    if (endpoints.len == 0) {
        std.debug.print("Error: No cluster endpoints configured in zlbench.toml\n", .{});
        return error.NoClusterEndpoints;
    }

    if (base_cli_cfg.selected_nodes) |selections| {
        for (selections) |selection| {
            for (endpoints) |endpoint| {
                if (endpoint.matchesSelection(selection)) break;
            } else return error.UnknownClusterNode;
        }
    }
    if (base_cli_cfg.connections < endpoints.len) return error.InsufficientConnections;
    if (base_cli_cfg.global_rate_limit) |rate| {
        _ = try endpointRate(rate, endpoints.len, 0);
    }
    if (jobCanceled(base_cli_cfg)) return error.Canceled;

    if (!quiet and !base_cli_cfg.json_output) {
        std.debug.print(">>> [Distributed Orchestration] Dispatching to {d} Source IP Endpoints <<<\n", .{endpoints.len});
    }

    // 分发前构建一致性门：宁可不开跑，也不要整场 FAIL 查不出原因（2026-10-26 事故回归防护）
    const ssh_probes = if (observer != null and !zl_cfg.cluster.use_agent_mode) try allocator.alloc(RemoteProbe, endpoints.len) else null;
    defer if (ssh_probes) |probes| allocator.free(probes);
    if (ssh_probes) |probes| @memset(probes, .{});
    verifyRemoteBuilds(allocator, zl_cfg, endpoints, base_cli_cfg, ssh_probes) catch |err| {
        if (err == error.RemoteBuildMismatch) {
            std.debug.print("Error: 远端构建一致性检查未通过，分发已拒绝（cluster.sha_check=false 可关闭，不建议）\n", .{});
        }
        return err;
    };

    const conns_per_ep = base_cli_cfg.connections / endpoints.len;
    var remainder = base_cli_cfg.connections % endpoints.len;

    // 分布式启动栅栏：所有节点对齐到同一墙钟时刻（CLOCK_REALTIME）开跑。
    // 3s 余量覆盖 ssh 拉起抖动；依赖节点间 NTP 同步（压测集群前提）。
    // 没有栅栏时 ssh 逐个拉起会让各节点测量窗口错开数秒，10s 级短测直接少算 10%~30%。
    const barrier_ns: u64 = if (base_cli_cfg.start_at_ns > 0)
        base_cli_cfg.start_at_ns
    else
        time.wallNs() + 3_000_000_000;

    var contexts = try allocator.alloc(WorkerCtx, endpoints.len);
    defer allocator.free(contexts);

    const threads = try allocator.alloc(std.Thread, endpoints.len);
    defer allocator.free(threads);

    var cancel = std.atomic.Value(bool).init(false);
    var started: usize = 0;
    defer for (contexts[0..started]) |*ctx| {
        if (ctx.result.latency_buckets) |b| allocator.free(b);
        if (ctx.result.worker_cpu_ids) |ids| allocator.free(ids);
        if (ctx.diag_buf) |d| allocator.free(d);
    };
    if (jobCanceled(base_cli_cfg)) return error.Canceled;

    for (endpoints, 0..) |ep, idx| {
        const assigned = conns_per_ep + if (remainder > 0) @as(usize, 1) else @as(usize, 0);
        if (remainder > 0) remainder -= 1;
        var endpoint_config = base_cli_cfg;
        endpoint_config.collect_worker_affinity = collect_per_node;
        if (base_cli_cfg.global_rate_limit) |rate| {
            endpoint_config.rate_limit = try endpointRate(rate, endpoints.len, idx);
            endpoint_config.global_rate_limit = null;
        }

        contexts[idx] = WorkerCtx{
            .allocator = allocator,
            .zl_cfg = zl_cfg,
            .base_cli_cfg = endpoint_config,
            .endpoint = ep,
            .assigned_conns = assigned,
            .start_at_ns = barrier_ns,
            .result = undefined,
            .cancel = &cancel,
            .observer = observer,
            .live_index = idx,
            .selected_count = endpoints.len,
            .ssh_live = if (ssh_probes) |probes| probes[idx].telemetry else false,
            .clock_check = if (ssh_probes) |probes| probes[idx].clock else null,
        };
        contexts[idx].publish(.queued, null);
    }
    try startNodeWorkers(contexts, threads, &cancel, &started, WorkerCtx.spawn);

    // 所有节点线程都必须 join。SSH 命令外层已加 `timeout`，远端必然在有界时间内返回；
    // 早期实现在全局超时后 break 却不 join：未结束的线程继续写 ctx.result，
    // 既泄漏线程，又与下面的聚合读取构成数据竞争。
    const node_timeout_ns: u64 = @as(u64, @intFromFloat((base_cli_cfg.duration_s + base_cli_cfg.warmup_s + NODE_TIMEOUT_GRACE_S) * 1_000_000_000.0));
    const start_ns = time.nanoTimestamp();
    var budget_reported = false;

    for (threads, 0..) |t, idx| {
        while (!contexts[idx].completed.load(.acquire)) {
            if (jobCanceled(base_cli_cfg)) cancel.store(true, .release);
            const elapsed = time.nanoTimestamp() - start_ns;
            if (elapsed >= node_timeout_ns and !budget_reported) {
                budget_reported = true;
                std.debug.print("  [!] Node budget {d:.1}s exceeded; still waiting for bounded remote timeout ({s})\n", .{
                    @as(f64, @floatFromInt(elapsed)) / 1_000_000_000.0,
                    endpoints[idx].ssh_host,
                });
            }
            time.sleepNs(20_000_000);
        }
        t.join();
    }

    // 汇聚分布式指标。
    // 关键：必须合并各节点的**真实直方图桶**，而不是用 p50/p90/p99/max 四个标量重建分布。
    // 早期实现后者的结果是 agg.latency.count > 0 但 buckets 全空，
    // percentile() 会穿过整个桶数组后落到 max_ns 兜底，使分布式报告的所有分位都等于 max。
    var agg = metrics.AggregatedMetrics{
        .total_workers = endpoints.len,
        .concurrency = base_cli_cfg.connections,
        .streams_per_conn = base_cli_cfg.streams,
        .duration_s = base_cli_cfg.duration_s,
        .target_rate_qps = if (base_cli_cfg.global_rate_limit) |rate| rate else @as(u64, base_cli_cfg.rate_limit) * endpoints.len,
    };

    var any_node_failed = false;
    var histogram_complete = true;
    var failure_histogram_complete = true;
    var observed_duration_s: f64 = 0;

    for (contexts) |*ctx| {
        const r = &ctx.result;
        if (!r.success) any_node_failed = true;
        observed_duration_s = @max(observed_duration_s, r.duration_s);

        addRemoteClientMetrics(&agg, r);
        if (r.generator) |generator| {
            agg.generator.merge(generator);
            if (endpoints.len == 1) agg.generator.available_cpu_count = generator.available_cpu_count;
        }

        agg.requests_sent += r.requests_sent;
        agg.drain_duration_s = @max(agg.drain_duration_s, r.drain_duration_s);
        agg.requests_completed += r.requests_completed;
        agg.requests_failed += r.requests_failed;
        agg.requests_aborted_at_stop += r.requests_aborted_at_stop;
        agg.requests_drained_completed += r.requests_drained_completed;
        agg.requests_drained_failed += r.requests_drained_failed;
        agg.requests_drained_non_2xx += r.requests_drained_non_2xx;
        agg.status_2xx += r.status_2xx;
        agg.status_3xx += r.status_3xx;
        agg.status_4xx += r.status_4xx;
        agg.status_5xx += r.status_5xx;
        agg.status_other += r.status_other;
        agg.errors_connect += r.errors_connect;
        agg.errors_timeout += r.errors_timeout;
        agg.errors_read_write += r.errors_read_write;
        agg.bytes_sent += r.bytes_sent;
        agg.bytes_received += r.bytes_received;

        if (!mergeFailureHistogram(&agg.failure_latency, r)) failure_histogram_complete = false;
        if (r.latency_count == 0) continue;
        const buckets = r.latency_buckets orelse {
            histogram_complete = false;
            continue;
        };
        var node_histogram = metrics.LatencyHistogram{
            .count = r.latency_count,
            .sum_ns = r.latency_sum_ns,
            .min_ns = r.latency_min_ns,
            .max_ns = r.latency_max_ns,
        };
        node_histogram.loadSparseBuckets(buckets) catch {
            histogram_complete = false;
            continue;
        };
        if (!node_histogram.isSelfConsistent()) {
            histogram_complete = false;
            continue;
        }
        agg.latency.merge(&node_histogram);
    }

    if (agg.latency.min_ns == std.math.maxInt(u64)) agg.latency.min_ns = 0;
    if (endpoints.len != 1) agg.generator.busiest_worker_id = null;

    // 用合并后的计数器重跑守恒式与门禁，而不是硬编码 valid = true。
    const canceled = cancel.load(.acquire);
    if (canceled) agg.duration_s = observed_duration_s;
    agg.finalize(base_cli_cfg.tolerate_errors);
    if (canceled) {
        agg.aborted = true;
        agg.valid = false;
        agg.validity_reason = "canceled";
    } else if (!histogram_complete or !agg.latency.isSelfConsistent()) {
        agg.valid = false;
        agg.validity_reason = "remote_latency_histogram_missing";
    } else if (!failure_histogram_complete) {
        agg.valid = false;
        agg.validity_reason = "remote_failure_latency_histogram_missing_or_invalid";
    } else if (any_node_failed) {
        agg.valid = false;
        agg.validity_reason = "remote_node_failed";
    }

    if (!quiet and !base_cli_cfg.json_output) {
        std.debug.print("------------------------------------------------------------------------------------\n", .{});
        std.debug.print("{s:<16} | {s:<16} | {s:<10} | {s:<12} | {s:<12} | {s:<6}\n", .{
            "Node Host",
            "Bind IP",
            "Conns",
            "QPS",
            "P99 Latency",
            "Status",
        });
        std.debug.print("------------------------------------------------------------------------------------\n", .{});
        for (contexts) |ctx| {
            const r = ctx.result;
            var qps_b: [32]u8 = undefined;
            const qps_str = std.fmt.bufPrint(&qps_b, "{d:.1}", .{r.qps}) catch "0";
            var p99_b: [32]u8 = undefined;
            const p99_str = std.fmt.bufPrint(&p99_b, "{d:.1} ms", .{r.p99_ms}) catch "0 ms";

            std.debug.print("{s:<16} | {s:<16} | {d:<10} | {s:<12} | {s:<12} | {s:<6}\n", .{
                r.endpoint.ssh_host,
                r.endpoint.bind_ip,
                r.conns,
                qps_str,
                p99_str,
                if (r.success) "OK" else "FAIL",
            });
            if (r.error_msg) |m| {
                std.debug.print("      [{s}] {s}\n", .{ r.endpoint.ssh_host, m });
            }
        }
        std.debug.print("------------------------------------------------------------------------------------\n", .{});
        const cluster_p50_ms = @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0;
        const cluster_p99_ms = @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0;
        std.debug.print("Cluster Aggregated QPS: {d:.2} | P50: {d:.2}ms | P99: {d:.2}ms | Errors: {d}\n", .{
            agg.qps,
            cluster_p50_ms,
            cluster_p99_ms,
            agg.requests_failed,
        });
        std.debug.print("Sample valid:   {} ({s})\n\n", .{ agg.valid, agg.validity_reason });
    }

    // per-node 明细：文本表按 endpoint 逐行打印，--json 消费方同样需要每节点计数才能
    // 定位劣化 endpoint（run -D --json 主路径）。仅当调用方显式声明会负责释放时才采集。
    // error_msg 指向 diag_buf/静态串，而 diag_buf 紧接着在下面集中释放，故必须 dupe 成独立所有权。
    // host/bind_ip 借用 ZlbenchConfig 内部字符串，其生命周期覆盖到 main.zig 打印完成，不 dupe。
    if (collect_per_node) {
        if (allocator.alloc(metrics.PerNodeMetric, endpoints.len)) |nm| {
            for (contexts, 0..) |*ctx, i| {
                const r = &ctx.result;
                nm[i] = .{
                    .generator = r.generator,
                    .worker_cpu_ids = r.worker_cpu_ids,
                    .host = r.endpoint.ssh_host,
                    .bind_ip = r.endpoint.bind_ip,
                    .conns = r.conns,
                    .success = r.success,
                    .qps = r.qps,
                    .p99_ms = r.p99_ms,
                    .duration_s = r.duration_s,
                    .target_rate_qps = ctx.base_cli_cfg.rate_limit,
                    .drain_duration_s = r.drain_duration_s,
                    .requests_sent = r.requests_sent,
                    .requests_completed = r.requests_completed,
                    .requests_failed = r.requests_failed,
                    .requests_aborted_at_stop = r.requests_aborted_at_stop,
                    .requests_drained_completed = r.requests_drained_completed,
                    .requests_drained_failed = r.requests_drained_failed,
                    .requests_drained_non_2xx = r.requests_drained_non_2xx,
                    .status_2xx = r.status_2xx,
                    .errors_connect = r.errors_connect,
                    .errors_timeout = r.errors_timeout,
                    .errors_read_write = r.errors_read_write,
                    .client_samples = r.client_samples,
                    .client_softnet_drops = r.client_softnet_drops,
                    .client_cpu_pct_peak = r.client_cpu_pct_peak,
                    .client_saturation = r.client_saturation,
                    .error_msg = if (r.error_msg) |m| allocator.dupe(u8, m) catch null else null,
                };
                ctx.result.worker_cpu_ids = null;
            }
            agg.per_node = nm;
        } else |_| {}
    }

    return agg;
}

test "cluster: parseRemoteBuildSha accepts new-binary json and rejects everything else" {
    const gpa = std.testing.allocator;
    const ok = try parseRemoteBuildSha(gpa, "{\"version\":\"0.5.0\",\"git_sha\":\"86377419b24e\"}\n");
    defer gpa.free(ok);
    try std.testing.expectEqualStrings("86377419b24e", ok);
    // MOTD/前导垃圾不影响：只取 '{'..'}' 包络
    const ok2 = try parseRemoteBuildSha(gpa, "Last login... {\"git_sha\":\"abc\"} bye");
    defer gpa.free(ok2);
    try std.testing.expectEqualStrings("abc", ok2);
    try std.testing.expectError(error.NoJson, parseRemoteBuildSha(gpa, "zlbench v0.5.0"));
    try std.testing.expectError(error.NoJson, parseRemoteBuildSha(gpa, "{\"git_sha\":\"abc\" (no close"));
    try std.testing.expectError(error.NoShaField, parseRemoteBuildSha(gpa, "{\"version\":\"0.5.0\"}"));
    try std.testing.expectError(error.NoShaField, parseRemoteBuildSha(gpa, "{\"git_sha\":\"\"}"));
    try std.testing.expectError(error.BadJson, parseRemoteBuildSha(gpa, "{oops}"));
}

test "cluster: normalizeHostKeyPolicy accepts ssh vocabulary and falls back" {
    try std.testing.expectEqualStrings("accept-new", normalizeHostKeyPolicy("accept-new"));
    try std.testing.expectEqualStrings("yes", normalizeHostKeyPolicy("yes"));
    try std.testing.expectEqualStrings("no", normalizeHostKeyPolicy("no"));
    try std.testing.expectEqualStrings("no", normalizeHostKeyPolicy("trust-everyone"));
    try std.testing.expectEqualStrings("no", normalizeHostKeyPolicy(""));
}

test "cluster: buildRemoteCommand keeps flag/value pairing and quotes hostile args" {
    const a = std.testing.allocator;
    var p = std.mem.zeroes(RemoteParams);
    p.url = "http://10.0.0.1:8080/";
    p.conns = 2000;
    p.threads = 8;
    p.streams = 1;
    p.duration_s = 30;
    p.warmup_s = 5;
    p.timeout_s = 10; // 与默认值一致 → 不应出现 --timeout
    p.proto = "h1";
    p.bind_ip = "192.168.2.31";
    p.method = "GET";
    p.headers = &.{"X-A:it's"};
    p.start_at_ns = 1234;

    const cmd = try buildRemoteCommand(a, p, "/usr/local/bin/zlbench");
    defer a.free(cmd);
    // flag/value 必须成对且各自成 token：收口到 Argv 后一旦顺序写错，这里立刻红
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'-c' '2000' '-t' '8' '-s' '1' '-d' '30.000s' '-p' 'h1' '-b' '192.168.2.31'") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'--warmup' '5.000s'") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "--timeout") == null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'--start-at-ns' '1234' '--json' 'http://10.0.0.1:8080/'") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'X-A:it'\\''s'") != null); // 单引号安全转义
    try std.testing.expect(std.mem.startsWith(u8, cmd, "timeout ")); // 外层硬超时兜底仍在
}

test "cluster: buildRemoteCommand + buildAgentBody forward IPv6, resolver, and explicit seed" {
    const a = std.testing.allocator;
    var p = std.mem.zeroes(RemoteParams);
    p.url = "http://10.0.0.1/";
    p.conns = 10;
    p.threads = 2;
    p.streams = 1;
    p.duration_s = 5;
    p.proto = "h1";
    p.method = "GET";
    p.headers = &.{};
    p.bind_ip = "192.168.2.31";
    p.prefer_ipv6 = true;
    p.dns_resolver = .zlstack;
    p.seed = 99;
    const cmd = try buildRemoteCommand(a, p, "/usr/bin/zlbench");
    defer a.free(cmd);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'--dns-resolver' 'zlstack'") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'--ipv6'") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "'--seed' '99' '--json'") != null);
    const body = try buildAgentBody(a, p);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"--bind\",\"192.168.2.31\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"--dns-resolver\",\"zlstack\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"--ipv6\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"--seed\",\"99\"") != null);

    // 未显式指定（默认）→ 两条路径都不注入，保持节点各自按墙钟取种子
    p.prefer_ipv6 = false;
    p.dns_resolver = .posix;
    p.seed = 0;
    const cmd2 = try buildRemoteCommand(a, p, "/usr/bin/zlbench");
    defer a.free(cmd2);
    try std.testing.expect(std.mem.indexOf(u8, cmd2, "--ipv6") == null);
    try std.testing.expect(std.mem.indexOf(u8, cmd2, "--seed") == null);
    const body2 = try buildAgentBody(a, p);
    defer a.free(body2);
    try std.testing.expect(std.mem.indexOf(u8, body2, "--dns-resolver") == null);
    try std.testing.expect(std.mem.indexOf(u8, body2, "--seed") == null);
}

test "cluster: parseSha256Hex normalizes case and rejects non-digest output" {
    const hex = "0123456789abcdefABCDEF00112233445566778899aabbccddeeff0011223344556677";
    const got = parseSha256Hex(hex).?;
    try std.testing.expectEqualStrings("0123456789abcdefabcd", got[0..20]);
    try std.testing.expect(parseSha256Hex("no digest here") == null);
    try std.testing.expect(parseSha256Hex(hex[0..63]) == null);
    var not_hex: [64]u8 = undefined;
    @memset(&not_hex, 'g');
    try std.testing.expect(parseSha256Hex(&not_hex) == null);
}

test {
    _ = @import("cluster_worker.zig");
}
