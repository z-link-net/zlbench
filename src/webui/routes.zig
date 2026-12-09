//! WebUI 路由：请求处理与各功能端点注册。
const std = @import("std");
pub const static = @import("static.zig");
pub const runner = @import("../scenarios/runner.zig");
pub const cluster = @import("../orchestrator/cluster.zig");
pub const report_mod = @import("../report/report.zig");
pub const time = @import("../stats/time.zig");
const signals = @import("../signals.zig");
const http_request = @import("../proto/http_request.zig");

const c = @cImport({
    @cInclude("sys/types.h");
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("arpa/inet.h");
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("stdlib.h");
    @cInclude("sys/time.h");
});

/// 基于 Linux futex 的 Mutex：锁竞争时线程睡眠而非自旋，高并发 API 请求下避免 CPU 空转浪费。
/// 比纯自旋锁在大规模并发下节能且吞吐稳定；临界区很短时首次仍走快速 cmpxchg 无争用路径。
const http_util = @import("http_util.zig");
const jobs = @import("jobs.zig");
const cli_import = @import("cli_import.zig");
const preflight = @import("preflight.zig");
const live_aggregate = @import("live_aggregate.zig");
const swallowed = @import("../swallowed.zig");
const BenchmarkJob = jobs.BenchmarkJob;
const MAX_JOBS = jobs.MAX_JOBS;
const authorized = http_util.authorized;
const contentTypeForPath = http_util.contentTypeForPath;
const escapeJsonString = http_util.escapeJsonString;
const jobSpecTooLong = jobs.jobSpecTooLong;
const loadHtmlFromAssets = http_util.loadHtmlFromAssets;
const loadStaticAsset = http_util.loadStaticAsset;
const nowSec = jobs.nowSec;
const parseJobSpecFromHttp = jobs.parseJobSpecFromHttp;
const persistJobLocked = jobs.persistJobLocked;
const putFixedField = jobs.putFixedField;
const routes_jobs = @import("routes_jobs.zig");
const sampleLatency = routes_jobs.sampleLatency;
const sampleValidity = routes_jobs.sampleValidity;
const soakVerdictJson = routes_jobs.soakVerdictJson;
const copyJobJson = routes_jobs.copyJobJson;
const sendHtmlResponse = http_util.sendHtmlResponse;
const sendJsonResponse = http_util.sendJsonResponse;
const sendNotFound = http_util.sendNotFound;
const sendStaticFileResponse = http_util.sendStaticFileResponse;
const targetRejection = jobs.targetRejection;
const Endpoint = cluster.Endpoint;
pub fn sendClusterPreflight(allocator: std.mem.Allocator, fd: c_int, req: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const spec = parseJobSpecFromHttp(scratch, req);
    if (!spec.distributed or spec.nodes.len == 0) {
        return sendJsonResponse(fd, 400, "{\"message\":\"Select at least one distributed endpoint\"}");
    }
    if (!try validateJob(scratch, fd, spec)) return;
    const items = try checkSelectedEndpoints(scratch, spec);
    const body = try std.json.Stringify.valueAlloc(scratch, items, .{});
    try sendJsonResponse(fd, 200, body);
}

fn checkSelectedEndpoints(allocator: std.mem.Allocator, spec: jobs.ParsedJobSpec) ![]preflight.Item {
    const cfg = http_util.g_zl_cfg orelse return error.NoClusterConfiguration;
    const endpoints = try cfg.cluster.getEndpointsFiltered(allocator, if (spec.nodes.len > 0) spec.nodes else null);
    defer allocator.free(endpoints);
    return preflight.check(allocator, &cfg.cluster, endpoints, spec.concurrency);
}

fn readyToSubmit(allocator: std.mem.Allocator, fd: c_int, spec: jobs.ParsedJobSpec) !bool {
    if (!try validateJob(allocator, fd, spec)) return false;
    if (!spec.distributed) return true;
    const busy = blk: {
        jobs.global_ui_state.lock.lock();
        defer jobs.global_ui_state.lock.unlock();
        break :blk jobs.global_ui_state.running or signals.requested();
    };
    if (busy) {
        try sendJsonResponse(fd, 429, "{\"status\":\"error\",\"message\":\"Another benchmark is already running\"}");
        return false;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const items = try checkSelectedEndpoints(scratch, spec);
    for (items) |item| {
        if (item.state != .failed) continue;
        const body = try std.json.Stringify.valueAlloc(scratch, .{
            .status = "error",
            .message = "Distributed preflight failed",
            .endpoints = items,
        }, .{});
        try sendJsonResponse(fd, 409, body);
        return false;
    }
    return true;
}

pub fn sendClusterNodesJson(allocator: std.mem.Allocator, fd: c_int) !void {
    const zl_cfg = http_util.g_zl_cfg orelse return sendJsonResponse(fd, 200, "{\"nodes\":[{\"id\":\"local\",\"ssh_host\":\"local\",\"bind_ip\":\"127.0.0.1\",\"local\":true}]}");
    const remote = try zl_cfg.cluster.getEndpoints(allocator);
    defer allocator.free(remote);
    var endpoints: std.ArrayListUnmanaged(Endpoint) = .empty;
    defer endpoints.deinit(allocator);
    try endpoints.append(allocator, .{ .ssh_host = "local", .bind_ip = "127.0.0.1", .local = true }); // allow-hardcoded: 本机端点默认回环地址
    for (remote) |ep| {
        if (zl_cfg.cluster.generators.len == 0 and zl_cfg.cluster.hosts.len == 0 and std.mem.eql(u8, ep.ssh_host, "127.0.0.1")) continue; // allow-hardcoded: 默认回环端点去重判定
        try endpoints.append(allocator, ep);
    }

    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(allocator);
    try list.appendSlice(allocator, "{\"nodes\":[");
    for (endpoints.items, 0..) |ep, idx| {
        if (idx > 0) try list.appendSlice(allocator, ",");
        const host = try escapeJsonString(allocator, ep.ssh_host);
        defer allocator.free(host);
        const bind_ip = try escapeJsonString(allocator, ep.bind_ip);
        defer allocator.free(bind_ip);
        const item = if (ep.local)
            try allocator.dupe(u8, "{\"id\":\"local\",\"ssh_host\":\"local\",\"bind_ip\":\"127.0.0.1\",\"local\":true}")
        else
            try std.fmt.allocPrint(allocator, "{{\"id\":\"endpoint:{s}@{s}\",\"ssh_host\":\"{s}\",\"bind_ip\":\"{s}\",\"local\":false}}", .{ host, bind_ip, host, bind_ip });
        defer allocator.free(item);
        try list.appendSlice(allocator, item);
    }
    try list.appendSlice(allocator, "]}");
    try sendJsonResponse(fd, 200, list.items);
}

/// WebSocket 实时推送——/ws/realtime 端点（P2-12）
/// 握手成功后每 1 秒推送一次状态 JSON 帧，直到客户端断开
/// WebSocket 实时推送——/ws/realtime 端点（P2-12）
/// 握手成功后每 1 秒推送一次状态 JSON 帧，直到客户端断开
pub fn handleWsRealtime(allocator: std.mem.Allocator, fd: c_int, req: []const u8) !void {
    _ = allocator;

    // 解析 Sec-WebSocket-Key
    const key_marker = "Sec-WebSocket-Key: ";
    const key_idx = std.mem.indexOf(u8, req, key_marker) orelse {
        try sendJsonResponse(fd, 400, "{\"status\":\"error\",\"message\":\"missing WebSocket key\"}");
        return;
    };
    const key_start = key_idx + key_marker.len;
    const key_end = std.mem.indexOfScalar(u8, req[key_start..], '\r') orelse key_start + 24;
    const ws_key = req[key_start .. key_start + key_end];

    // 计算 Sec-WebSocket-Accept
    const ws_frame = @import("../proto/websocket_frame.zig");
    var sec_key: [24]u8 = [_]u8{0} ** 24;
    var expected_accept: [28]u8 = [_]u8{0} ** 28;
    const copy_len = @min(ws_key.len, 24);
    @memcpy(sec_key[0..copy_len], ws_key[0..copy_len]);
    ws_frame.computeSecWebSocketAccept(&sec_key, &expected_accept);

    // 发送 101 Switching Protocols 握手响应
    var resp_buf: [256]u8 = undefined;
    const resp = try std.fmt.bufPrint(
        &resp_buf,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
        .{expected_accept[0..28]},
    );
    _ = c.send(fd, resp.ptr, resp.len, 0);

    // 循环推送状态帧，每 1 秒一次
    while (!signals.requested()) {
        var json_buf: [1024]u8 = undefined;
        var json_str: []const u8 = "";

        {
            jobs.global_ui_state.lock.lock();
            defer jobs.global_ui_state.lock.unlock();

            var active_qps: f64 = 0.0;
            var active_p99: f64 = 0.0;
            var active_conns: usize = 0;
            var active_errors: u64 = 0;
            var active_elapsed: f64 = 0.0;

            if (jobs.global_ui_state.latestJob()) |last_job| {
                active_qps = last_job.qps;
                active_p99 = last_job.p99_ms;
                active_conns = last_job.concurrency;
                active_errors = last_job.errors;
                active_elapsed = last_job.elapsed_s;
            }

            json_str = std.fmt.bufPrint(&json_buf,
                \\{{"running":{any},"qps":{d:.2},"p99_ms":{d:.2},"conns":{d},"errors":{d},"elapsed_s":{d:.1}}}
            , .{
                jobs.global_ui_state.running,
                active_qps,
                active_p99,
                active_conns,
                active_errors,
                active_elapsed,
            }) catch break;
        }

        // 编码为 WebSocket 文本帧（服务端→客户端，不 mask）
        const header = ws_frame.FrameHeader{
            .fin = true,
            .opcode = .text,
            .masked = false,
            .payload_len = json_str.len,
        };
        var frame_buf: [1100]u8 = undefined;
        const frame_len = ws_frame.encodeFrame(header, json_str, &frame_buf) catch break;

        const sent = c.send(fd, frame_buf[0..frame_len].ptr, frame_len, 0);
        if (sent <= 0) break; // 客户端断开

        // 检查客户端是否发送了 close 帧
        var peek_buf: [16]u8 = undefined;
        const peek_n = c.recv(fd, &peek_buf, peek_buf.len, c.MSG_DONTWAIT);
        if (peek_n > 0) {
            // 检查是否 close 帧（opcode 0x8）
            if (peek_n >= 1 and (peek_buf[0] & 0x0F) == 0x8) break;
        }

        // 休眠 1 秒
        time.sleepNs(1_000_000_000);
    }
}

pub fn sendStatusJson(allocator: std.mem.Allocator, fd: c_int) !void {
    const body = blk: {
        const state = &jobs.global_ui_state;
        state.lock.lock();
        defer state.lock.unlock();
        const job = state.latestJob() orelse &BenchmarkJob{};
        const live = if (state.running) state.live_sample else null;
        const now = time.nanoTimestamp();
        const clock_blocked = state.running and state.live_clock_out_of_budget;
        const aggregate = if (state.running and !clock_blocked) live_aggregate.summarize(state.live_endpoints.items, now) else null;
        const finished = !state.running and job.sample_valid != null;
        const error_rate_basis: ?[]const u8 = if (live != null or aggregate != null) "interval_terminal" else if (finished) "job_sent" else null;
        break :blk try std.json.Stringify.valueAlloc(allocator, .{
            .running = state.running,
            .stopping = state.running and state.stop_requested.load(.acquire),
            .phase = if (state.running) state.live_phase else null,
            .live_endpoints = if (state.running) state.live_endpoints.items else &.{},
            .clock_ns = now,
            .live_clock_out_of_budget = clock_blocked,
            .live_cluster = aggregate,
            .job_id = if (state.running) job.id() else "",
            .latest_job_id = job.id(),
            .auth_required = http_util.g_api_token.len != 0,
            .sample_valid = job.sample_valid,
            .soak_verdict = job.soak_verdict,
            .overall_sla_pass = job.overall_sla_pass,
            .validity_reason = job.validityReason(),
            .qps = if (live) |sample| @as(f64, @floatFromInt(sample.delta_requests)) / sample.interval_s else if (aggregate) |summary| summary.qps else if (finished) job.qps else @as(?f64, null),
            .mb_s = if (live) |sample| @as(f64, @floatFromInt(sample.delta_bytes)) / sample.interval_s / (1024 * 1024) else if (aggregate) |summary| summary.mb_s else if (finished) job.mb_s else @as(?f64, null),
            .p50_ms = if (live) |sample| sampleLatency(sample.p50_ns) else if (aggregate) |summary| summary.p50_ms else if (finished) job.p50_ms else @as(?f64, null),
            .p99_ms = if (live) |sample| sampleLatency(sample.p99_ns) else if (aggregate) |summary| summary.p99_ms else if (finished) job.p99_ms else @as(?f64, null),
            .concurrency = job.concurrency,
            .knee_conns = job.knee_conns,
            .errors = if (finished) job.errors else @as(?u64, null),
            .transport_errors = if (live) |sample| sample.total_errors else @as(?u64, null),
            .error_rate = if (live) |sample| sample.outcomes.errorRatePct() else if (aggregate) |summary| summary.error_rate_pct else if (finished) job.error_rate_pct else @as(?f64, null),
            .error_rate_basis = error_rate_basis,
            .interval_outcomes = if (live) |sample| sample.outcomes else if (aggregate) |summary| summary.outcomes else null,
            .elapsed_s = if (live) |sample| sample.elapsed_s else if (finished) job.elapsed_s else @as(?f64, null),
            .total_duration_s = job.duration_s,
            .total_jobs = state.job_count,
        }, .{});
    };
    defer allocator.free(body);
    try sendJsonResponse(fd, 200, body);
}

fn validateJob(allocator: std.mem.Allocator, fd: c_int, spec: jobs.ParsedJobSpec) !bool {
    const threads = spec.thread_count orelse 1;
    const valid_soak = if (spec.soak_settings) |settings|
        std.math.isFinite(settings.interval_s) and settings.interval_s >= 1 and
            std.math.isFinite(settings.endpoint_min_qps) and settings.endpoint_min_qps >= 0 and
            std.math.isFinite(settings.max_rss_growth_pct) and settings.max_rss_growth_pct >= 0
    else
        true;
    const issue: ?[]const u8 = if (spec.target_url.len == 0)
        "target_url (or url) is required"
    else if (jobSpecTooLong(spec) != null)
        "job field exceeds storage limit"
    else if (!std.mem.eql(u8, spec.scenario, "blast") and !std.mem.eql(u8, spec.scenario, "soak"))
        "unsupported scenario for the WebUI benchmark API"
    else if (spec.invalid_options)
        "invalid load, transport or cluster node options"
    else if (spec.protocol == null or spec.dns_resolver == null)
        "unsupported protocol or DNS resolver"
    else if (spec.ca_file.len > 0 and spec.protocol != .h3)
        "ca_file is only supported for HTTP/3"
    else if (spec.allow_mldsa and spec.protocol != .h3)
        "allow_mldsa is only supported for HTTP/3"
    else if (spec.ca_file.len > 0 and !spec.verify_tls)
        "ca_file requires verify_tls"
    else if (spec.allow_mldsa and !spec.verify_tls)
        "allow_mldsa requires verify_tls"
    else if (spec.allow_mldsa and spec.ca_file.len == 0)
        "allow_mldsa requires ca_file"
    else if (spec.crl_file.len > 0 and spec.protocol != .h3)
        "crl_file is only supported for HTTP/3"
    else if (spec.crl_file.len > 0 and (!spec.verify_tls or !spec.allow_mldsa or spec.ca_file.len == 0))
        "crl_file requires verify_tls, allow_mldsa and ca_file"
    else if (spec.global_rate_limit != null and
        (spec.global_rate_limit.? == 0 or spec.rate_limit != null or !spec.distributed or
            (!std.mem.eql(u8, spec.scenario, "blast")) or
            (spec.protocol != .h1 and spec.protocol != .h2 and spec.protocol != .h3)))
        "global_rate_limit requires a positive rate for distributed HTTP/1.1, HTTP/2 or HTTP/3 blast and excludes rate_limit"
    else if (spec.streams == 0 or !std.math.isFinite(spec.warmup_s orelse 0) or
        (spec.warmup_s orelse 0) < 0 or
        (spec.warmup_s orelse 0) + spec.duration_s >= @as(f64, @floatFromInt(@as(u64, 1) << 63)) / 1e9)
        "invalid streams or warmup duration"
    else if (!valid_soak or spec.concurrency == 0 or threads == 0 or threads > spec.concurrency or
        !std.math.isFinite(spec.duration_s) or spec.duration_s <= 0 or
        spec.duration_s >= @as(f64, @floatFromInt(@as(u64, 1) << 63)) / 1e9 or
        !std.math.isFinite(spec.max_p99_ms) or spec.max_p99_ms < 0 or
        !std.math.isFinite(spec.min_qps) or spec.min_qps < 0 or
        !std.math.isFinite(spec.max_error_rate) or spec.max_error_rate < 0 or spec.max_error_rate > 100)
        "invalid concurrency, duration or SLA thresholds"
    else
        targetRejection(spec.target_url);
    if (issue) |message| {
        const escaped = try escapeJsonString(allocator, message);
        defer allocator.free(escaped);
        const body = try std.fmt.allocPrint(allocator, "{{\"status\":\"error\",\"message\":\"{s}\"}}", .{escaped});
        defer allocator.free(body);
        try sendJsonResponse(fd, 400, body);
        return false;
    }
    if (spec.distributed) {
        const cfg = http_util.g_zl_cfg orelse {
            try sendJsonResponse(fd, 400, "{\"status\":\"error\",\"message\":\"No cluster configuration\"}");
            return false;
        };
        const endpoints = try cfg.cluster.getEndpointsFiltered(allocator, if (spec.nodes.len > 0) spec.nodes else null);
        defer allocator.free(endpoints);
        if (endpoints.len == 0) {
            try sendJsonResponse(fd, 400, "{\"status\":\"error\",\"message\":\"No matching cluster endpoints\"}");
            return false;
        }
        if (spec.global_rate_limit) |rate| {
            if (rate < endpoints.len) {
                try sendJsonResponse(fd, 400, "{\"status\":\"error\",\"message\":\"Global QPS must cover all selected endpoints\"}");
                return false;
            }
        }
        if (spec.concurrency < endpoints.len) {
            try sendJsonResponse(fd, 400, "{\"status\":\"error\",\"message\":\"Connections must cover all selected endpoints\"}");
            return false;
        }
        for (spec.nodes) |node| {
            for (endpoints) |endpoint| {
                if (endpoint.matchesSelection(node)) break;
            } else {
                try sendJsonResponse(fd, 400, "{\"status\":\"error\",\"message\":\"Unknown cluster node selected\"}");
                return false;
            }
        }
    }
    return true;
}

pub fn sendScenarioPresets(allocator: std.mem.Allocator, fd: c_int) !void {
    const defaults: http_util.config_mod.ZlbenchConfig = .{ .allocator = allocator };
    const cfg = http_util.g_zl_cfg orelse &defaults;
    const body = try std.json.Stringify.valueAlloc(allocator, .{
        .soak = .{
            .duration_s = cfg.soak.duration_s,
            .concurrency = cfg.soak.concurrency,
            .min_qps = cfg.sla.min_qps,
            .max_p99_ms = cfg.sla.max_p99_ms,
            .max_error_rate = cfg.sla.max_error_rate,
        },
    }, .{});
    defer allocator.free(body);
    try sendJsonResponse(fd, 200, body);
}

fn savedRun(allocator: std.mem.Allocator, spec: jobs.ParsedJobSpec) !jobs.SavedRun {
    const hash = @import("../stats/environ.zig").executableSha256();
    var result: jobs.SavedRun = .{
        .spec = spec,
        .transport = .local,
        .controller_sha256 = if (hash) |digest| try allocator.dupe(u8, &digest) else null,
    };
    result.spec.thread_count = spec.threadCount();
    result.spec.nodes = &.{};
    if (!spec.distributed) return result;
    const cfg = http_util.g_zl_cfg orelse return error.NoClusterConfiguration;
    const cluster_cfg = &cfg.cluster;
    const endpoints = try cluster_cfg.getEndpointsFiltered(allocator, if (spec.nodes.len > 0) spec.nodes else null);
    const ids = try allocator.alloc([]const u8, endpoints.len);
    for (endpoints, ids) |endpoint, *id| {
        id.* = if (endpoint.local)
            "local"
        else
            try std.fmt.allocPrint(allocator, "endpoint:{s}@{s}", .{ endpoint.ssh_host, endpoint.bind_ip });
    }
    result.spec.nodes = ids;
    result.transport = if (cluster_cfg.use_agent_mode) .agent else .ssh;
    if (cluster_cfg.use_agent_mode) result.agent_port = cluster_cfg.agent_port else result.ssh_bind_ip = cluster_cfg.bind_ip;
    return result;
}

fn admitJob(config: jobs.SavedRun) !struct { slot: usize, number: usize } {
    const spec = config.spec;
    const history_allocator = std.heap.page_allocator;
    const config_json = try std.json.Stringify.valueAlloc(history_allocator, config, .{});
    errdefer history_allocator.free(config_json);
    jobs.global_ui_state.lock.lock();
    defer jobs.global_ui_state.lock.unlock();
    if (jobs.global_ui_state.running or signals.requested()) return error.Busy;
    const allocated = jobs.global_ui_state.allocateJobSlot();
    const job = allocated.job;
    if (job.endpoint_json) |detail| std.heap.page_allocator.free(detail);
    if (job.run_config_json) |old| history_allocator.free(old);
    if (job.soak_json) |old| history_allocator.free(old);
    jobs.global_ui_state.live_sample = null;
    jobs.global_ui_state.live_phase = null;
    jobs.global_ui_state.live_endpoints.clearRetainingCapacity();
    jobs.global_ui_state.live_clock_out_of_budget = false;
    if (jobs.global_ui_state.soak) |*previous| previous.deinit(history_allocator);
    jobs.global_ui_state.soak = if (spec.soak_settings) |settings| .{
        .settings = settings,
        .expected_endpoints = if (spec.distributed) spec.nodes.len else 1,
    } else null;
    job.* = .{
        .concurrency = spec.concurrency,
        .duration_s = spec.duration_s,
        .max_p99_ms = spec.max_p99_ms,
        .min_qps = spec.min_qps,
        .max_error_rate = spec.max_error_rate,
        .status = .RUNNING,
        .created_at_s = nowSec(),
        .run_config_json = config_json,
    };
    const id = std.fmt.bufPrint(&job.job_id_buf, "job-{d}", .{allocated.job_num}) catch unreachable; // unreachable-proof: usize in decimal plus job- fits 32 bytes
    job.job_id_len = id.len;
    _ = putFixedField(&job.project_buf, &job.project_len, spec.project);
    _ = putFixedField(&job.target_url_buf, &job.target_url_len, spec.target_url);
    _ = putFixedField(&job.scenario_buf, &job.scenario_len, spec.scenario);
    jobs.global_ui_state.stop_requested.store(false, .release);
    jobs.global_ui_state.running = true;
    persistJobLocked(job);
    return .{ .slot = allocated.slot, .number = allocated.job_num };
}

pub fn serveBlockingBenchmark(allocator: std.mem.Allocator, fd: c_int, req: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const spec = parseJobSpecFromHttp(arena.allocator(), req);
    if (!try readyToSubmit(allocator, fd, spec)) return;
    const config = try savedRun(arena.allocator(), spec);
    const admission = admitJob(config) catch |err| {
        if (err != error.Busy) return err;
        try sendJsonResponse(fd, 429, "{\"status\":\"error\",\"message\":\"Another benchmark is already running\"}");
        return;
    };
    const job = jobs.executeJob(allocator, admission.slot, config.spec);
    const project = try escapeJsonString(arena.allocator(), job.project());
    const target_url = try escapeJsonString(arena.allocator(), job.targetUrl());
    const reason = try escapeJsonString(arena.allocator(), job.validityReason());
    var json_buf: [4096]u8 = undefined;
    const json_str = try std.fmt.bufPrint(&json_buf,
        \\{{
        \\  "status": "{s}",
        \\  "job_id": "{s}",
        \\  "project": "{s}",
        \\  "target_url": "{s}",
        \\  "sla_pass": {any},
        \\  "soak_verdict": {s},
        \\  "overall_sla_pass": {s},
        \\  "sample_valid": {s},
        \\  "validity_reason": "{s}",
        \\  "sla_verdict": "{s}",
        \\  "exit_code": {d},
        \\  "metrics": {{
        \\    "qps": {d:.2},
        \\    "p50_ms": {d:.2},
        \\    "p90_ms": {d:.2},
        \\    "p99_ms": {d:.2},
        \\    "errors": {d},
        \\    "error_rate_pct": {d:.2},
        \\    "throughput_mb_s": {d:.2},
        \\    "total_requests": {d}
        \\  }},
        \\  "links": {{
        \\    "summary_md": "/api/v1/jobs/{s}/summary.md",
        \\    "report_html": "/api/v1/jobs/{s}/report.html",
        \\    "metrics": "/api/v1/jobs/{s}/metrics"
        \\  }}
        \\}}
    , .{
        job.status.asString(),
        job.id(),
        project,
        target_url,
        job.sla_pass,
        soakVerdictJson(job.soak_verdict),
        sampleValidity(job.overall_sla_pass),
        sampleValidity(job.sample_valid),
        reason,
        if (job.sla_pass) "PASS" else "FAIL",
        if (job.sla_pass) @as(i32, 0) else @as(i32, 2),
        job.qps,
        job.p50_ms,
        job.p90_ms,
        job.p99_ms,
        job.errors,
        job.error_rate_pct,
        job.mb_s,
        job.total_requests,
        job.id(),
        job.id(),
        job.id(),
    });

    const http_status: u16 = if (job.status == .FAILED) 500 else if (job.sla_pass) 200 else 412;
    try sendJsonResponse(fd, http_status, json_str);
}

pub fn handleAsyncJobSubmit(allocator: std.mem.Allocator, fd: c_int, req: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const spec = parseJobSpecFromHttp(arena.allocator(), req);
    if (!try readyToSubmit(allocator, fd, spec)) return;
    const config = try savedRun(arena.allocator(), spec);
    try startAsyncJob(allocator, fd, &arena, config);
}

pub fn handleJobImport(allocator: std.mem.Allocator, fd: c_int, req: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const hdr_end = std.mem.indexOf(u8, req, "\r\n\r\n") orelse {
        try sendJsonResponse(fd, 400, "{\"status\":\"error\",\"message\":\"missing request body\"}");
        return;
    };
    const body = req[hdr_end + 4 ..];
    const job = cli_import.importCliJob(arena.allocator(), body) catch |err| {
        const msg = switch (err) {
            error.EmptyCliLog => "CLI log body is empty",
            error.InvalidImportPayload => "invalid JSON payload; expected {\"log\": \"...\"}",
            error.UnrecognizedCliLog => "unrecognized CLI output; missing Requests:/Throughput: summary",
            error.FieldTooLong => "project, target_url, or protocol exceeds maximum length",
            else => "failed to import CLI log",
        };
        var err_buf: [256]u8 = undefined;
        const err_json = try std.fmt.bufPrint(&err_buf, "{{\"status\":\"error\",\"message\":\"{s}\"}}", .{msg});
        try sendJsonResponse(fd, 400, err_json);
        return;
    };
    var resp_buf: [512]u8 = undefined;
    const resp_json = try std.fmt.bufPrint(
        &resp_buf,
        "{{\"status\":\"ok\",\"job_id\":\"{s}\",\"qps\":{d:.2},\"p99_ms\":{d:.2},\"sample_valid\":{any},\"sla_pass\":{any}}}",
        .{ job.id(), job.qps, job.p99_ms, job.sample_valid orelse false, job.sla_pass },
    );
    try sendJsonResponse(fd, 201, resp_json);
}

pub fn handleJobRerun(allocator: std.mem.Allocator, fd: c_int, id: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const source = (try copyJobJson(scratch, id, .run_config)) orelse return sendNotFound(fd);
    const config = std.json.parseFromSliceLeaky(jobs.SavedRun, scratch, source, .{}) catch {
        return sendJsonResponse(fd, 409, "{\"message\":\"Replay configuration is unavailable for this job\"}");
    };
    if (config.version != 1) {
        return sendJsonResponse(fd, 409, "{\"message\":\"Unsupported replay configuration version\"}");
    }
    const current = savedRun(scratch, config.spec) catch |err| {
        if (err != error.NoClusterConfiguration) return err;
        return sendJsonResponse(fd, 409, "{\"message\":\"Cluster configuration has changed\"}");
    };
    if (current.transport != config.transport or current.agent_port != config.agent_port or
        !std.mem.eql(u8, current.ssh_bind_ip orelse "", config.ssh_bind_ip orelse "") or
        !sameEndpointOrder(current.spec.nodes, config.spec.nodes))
    {
        return sendJsonResponse(fd, 409, "{\"message\":\"Cluster transport or selected endpoints have changed\"}");
    }
    if (!try readyToSubmit(allocator, fd, config.spec)) return;
    try startAsyncJob(allocator, fd, &arena, current);
}

fn sameEndpointOrder(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left, right)) return false;
    }
    return true;
}

fn startAsyncJob(allocator: std.mem.Allocator, fd: c_int, arena: *std.heap.ArenaAllocator, config: jobs.SavedRun) !void {
    const spec = config.spec;
    const project = try escapeJsonString(allocator, spec.project);
    defer allocator.free(project);
    const admission = admitJob(config) catch |err| {
        if (err != error.Busy) return err;
        try sendJsonResponse(fd, 429, "{\"status\":\"error\",\"message\":\"Another benchmark is already running\"}");
        return;
    };
    const thread = std.Thread.spawn(.{}, jobs.runAsyncJobWorker, .{ allocator, arena.*, admission.slot, spec }) catch {
        jobs.global_ui_state.lock.lock();
        const job = &jobs.global_ui_state.jobs[admission.slot];
        job.status = .FAILED;
        job.sample_valid = false;
        _ = putFixedField(&job.reason_buf, &job.reason_len, "worker_start_failed");
        persistJobLocked(job);
        jobs.global_ui_state.running = false;
        jobs.global_ui_state.lock.unlock();
        try sendJsonResponse(fd, 500, "{\"status\":\"error\",\"message\":\"Failed to spawn worker\"}");
        return;
    };
    arena.* = std.heap.ArenaAllocator.init(allocator);
    thread.detach();

    var id_buf: [32]u8 = undefined;
    const id = try std.fmt.bufPrint(&id_buf, "job-{d}", .{admission.number});
    var resp_buf: [1024]u8 = undefined;
    const resp_json = try std.fmt.bufPrint(&resp_buf, "{{\"status\":\"ok\",\"job_id\":\"{s}\",\"project\":\"{s}\",\"state\":\"RUNNING\",\"poll_url\":\"/api/v1/jobs/{s}\"}}", .{ id, project, id });
    try sendJsonResponse(fd, 201, resp_json);
}
