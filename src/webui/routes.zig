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
const sendHtmlResponse = http_util.sendHtmlResponse;
const sendJsonResponse = http_util.sendJsonResponse;
const sendNotFound = http_util.sendNotFound;
const sendStaticFileResponse = http_util.sendStaticFileResponse;
const targetRejection = jobs.targetRejection;
const Endpoint = cluster.Endpoint;
/// 线程入口：处理完客户端后递减并发计数器
pub fn handleClientThread(allocator: std.mem.Allocator, fd: c_int) void {
    defer {
        _ = c.close(fd);
        _ = http_util.g_concurrent_requests.fetchSub(1, .release);
    }
    handleClient(allocator, fd) catch |err| {
        std.debug.print("WebUI API error: {any}\n", .{err});
    };
}

pub fn handleClient(allocator: std.mem.Allocator, fd: c_int) !void {
    // 收齐 header + Content-Length body 再解析（评审 P1-5：旧实现单次 recv 当收齐，
    // 分片送达随机 400、>8KB 的 job 提交体不可用）；超限显式 413。
    var req_buf: [32768]u8 = undefined;
    const req = http_request.readRequest(fd, &req_buf) catch |err| {
        if (err == error.TooLarge) {
            const msg = "HTTP/1.1 413 Content Too Large\r\nConnection: close\r\n\r\n";
            _ = c.send(fd, msg.ptr, msg.len, 0);
        }
        return;
    };

    var first_line_end: usize = 0;
    while (first_line_end < req.len and req[first_line_end] != '\r' and req[first_line_end] != '\n') : (first_line_end += 1) {}
    const first_line = req[0..first_line_end];

    var it = std.mem.splitScalar(u8, first_line, ' ');
    const method = it.next() orelse return;
    const raw_path = it.next() orelse return;
    const stop_query = "/api/stop?job_id=";

    // 路由分发
    if (std.mem.eql(u8, method, "GET") or std.mem.eql(u8, method, "HEAD")) {
        const is_head = std.mem.eql(u8, method, "HEAD");
        if (std.mem.eql(u8, raw_path, "/") or std.mem.eql(u8, raw_path, "/index.html")) {
            // 优先从文件系统读取 HTML（支持热更新），失败时回退到嵌入版本
            const html = loadHtmlFromAssets(allocator);
            defer if (html.ptr != static.INDEX_HTML.ptr) allocator.free(html);
            try sendHtmlResponse(fd, html, is_head);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/assets/") or
            std.mem.startsWith(u8, raw_path, "/js/") or
            std.mem.eql(u8, raw_path, "/styles.css"))
        {
            // 静态资源文件服务（CSS/JS/图片等），支持热更新
            if (loadStaticAsset(allocator, raw_path)) |asset| {
                defer allocator.free(asset);
                try sendStaticFileResponse(fd, asset, contentTypeForPath(raw_path), is_head);
            } else {
                try sendNotFound(fd);
            }
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/status")) {
            try sendStatusJson(allocator, fd);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/scenarios")) {
            try sendScenarioPresets(allocator, fd);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/cluster/nodes") or std.mem.eql(u8, raw_path, "/api/cluster")) {
            try sendClusterNodesJson(allocator, fd);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/v1/jobs/import") or std.mem.eql(u8, raw_path, "/api/jobs/import")) {
            try handleJobImport(allocator, fd, req);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/v1/jobs") or std.mem.eql(u8, raw_path, "/api/jobs")) {
            // 序列化失败（如 OOM）必须回显式 500，禁止静默回 0 字节。
            sendJobListJson(allocator, fd) catch |err| {
                std.debug.print("WebUI job list error: {any}\n", .{err});
                sendJsonResponse(fd, 500, "{\"status\":\"error\",\"message\":\"job list serialization failed\"}") catch {
                    swallowed.note(.webui_send);
                };
                return;
            };
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/v1/jobs/") or std.mem.startsWith(u8, raw_path, "/api/jobs/")) {
            try handleJobDetailRoute(allocator, fd, raw_path);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/export") or std.mem.eql(u8, raw_path, "/metrics")) {
            try sendExportResponse(allocator, fd, raw_path);
            return;
        } else if (std.mem.eql(u8, raw_path, "/ws/realtime")) {
            // P2-12: WebSocket 实时推送端点
            try handleWsRealtime(allocator, fd, req);
            return;
        }
    } else if (std.mem.eql(u8, method, "POST")) {
        // 所有写操作端点统一鉴权
        if (!authorized(req)) {
            try sendJsonResponse(fd, 401, "{\"status\":\"error\",\"message\":\"unauthorized\"}");
            return;
        }
        if (std.mem.eql(u8, raw_path, "/api/cluster/preflight")) {
            try sendClusterPreflight(allocator, fd, req);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/v1/benchmark") or std.mem.startsWith(u8, raw_path, "/api/benchmark")) {
            try serveBlockingBenchmark(allocator, fd, req);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/v1/jobs/") and
            (std.mem.endsWith(u8, raw_path, "/pin") or std.mem.endsWith(u8, raw_path, "/unpin")))
        {
            const pin = std.mem.endsWith(u8, raw_path, "/pin");
            const suffix = if (pin) "/pin".len else "/unpin".len;
            if (raw_path.len <= "/api/v1/jobs/".len + suffix) return sendNotFound(fd);
            const id = raw_path["/api/v1/jobs/".len .. raw_path.len - suffix];
            if (id.len == 0 or std.mem.indexOfScalar(u8, id, '/') != null) return sendNotFound(fd);
            jobs.changeBaseline(allocator, id, if (pin) .pin else .unpin) catch |err| switch (err) {
                error.JobNotFound => return sendNotFound(fd),
                error.InvalidBaseline => return sendJsonResponse(fd, 409, "{\"message\":\"Only completed, valid jobs with saved evidence can be pinned\"}"),
                error.BaselineLimit => return sendJsonResponse(fd, 409, "{\"message\":\"The baseline archive is full\"}"),
                else => return sendJsonResponse(fd, 500, "{\"message\":\"Could not update the baseline archive\"}"),
            };
            try sendJsonResponse(fd, 200, if (pin) "{\"pinned\":true}" else "{\"pinned\":false}");
            return;
        } else if (raw_path.len > "/api/v1/jobs//rerun".len and
            std.mem.startsWith(u8, raw_path, "/api/v1/jobs/") and std.mem.endsWith(u8, raw_path, "/rerun"))
        {
            const id = raw_path["/api/v1/jobs/".len .. raw_path.len - "/rerun".len];
            try handleJobRerun(allocator, fd, id);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/v1/jobs/import") or std.mem.eql(u8, raw_path, "/api/jobs/import")) {
            try handleJobImport(allocator, fd, req);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/v1/jobs") or std.mem.eql(u8, raw_path, "/api/jobs")) {
            // CI/CD 核心：异步 Job 提交出口
            try handleAsyncJobSubmit(allocator, fd, req);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/start")) {
            try handleAsyncJobSubmit(allocator, fd, req);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/stop") or std.mem.startsWith(u8, raw_path, stop_query)) {
            const id = if (std.mem.startsWith(u8, raw_path, stop_query)) raw_path[stop_query.len..] else null;
            const stopped = requestJobStop(id);
            try sendJsonResponse(fd, if (stopped) 200 else 409, if (stopped)
                "{\"status\":\"ok\",\"message\":\"Stop requested\"}"
            else
                "{\"status\":\"error\",\"message\":\"No matching job is running\"}");
            return;
        }
    }

    try sendNotFound(fd);
}

fn sendClusterPreflight(allocator: std.mem.Allocator, fd: c_int, req: []const u8) !void {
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
    try endpoints.append(allocator, .{ .ssh_host = "local", .bind_ip = "127.0.0.1", .local = true });
    for (remote) |ep| {
        if (zl_cfg.cluster.generators.len == 0 and zl_cfg.cluster.hosts.len == 0 and std.mem.eql(u8, ep.ssh_host, "127.0.0.1")) continue;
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

/// P2-12: WebSocket 实时推送——/ws/realtime 端点
/// 握手成功后每 1 秒推送一次状态 JSON 帧，直到客户端断开
/// P2-12: WebSocket 实时推送——/ws/realtime 端点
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

fn sampleLatency(ns: u64) ?f64 {
    if (ns == 0) return null;
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

pub fn sendJobListJson(allocator: std.mem.Allocator, fd: c_int) !void {
    // 动态缓冲：单条含最长 256B 的 target_url，MAX_JOBS=32 时总长可超 16KB；
    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(allocator);

    // 锁内仅拷贝紧凑的 BenchmarkJob 快照，大幅降低全局 UI 状态锁的持有时间
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const baseline_records = try jobs.loadBaselines(scratch);
    const jobs_snapshot = try scratch.alloc(BenchmarkJob, jobs.MAX_JOBS + baseline_records.len);
    var count: usize = 0;
    var start_slot: usize = 0;
    {
        jobs.global_ui_state.lock.lock();
        defer jobs.global_ui_state.lock.unlock();

        count = jobs.global_ui_state.job_count;
        if (count > 0) {
            @memcpy(jobs_snapshot[0..count], jobs.global_ui_state.jobs[0..count]);
            for (jobs_snapshot[0..count]) |*snapshot| {
                if (snapshot.run_config_json) |config| {
                    snapshot.run_config_json = try scratch.dupe(u8, config);
                    snapshot.endpoint_json = null;
                } else if (snapshot.endpoint_json) |detail| {
                    snapshot.endpoint_json = try scratch.dupe(u8, detail);
                }
            }
            start_slot = if (count == jobs.MAX_JOBS) jobs.global_ui_state.next_slot else 0;
        }
    }

    const live_count = count;
    for (baseline_records) |*record| {
        for (jobs_snapshot[0..live_count]) |*job| {
            if (std.mem.eql(u8, job.id(), record.job_id)) break;
        } else {
            const snapshot = &jobs_snapshot[count];
            snapshot.* = .{};
            if (!jobs.fillJobFromRecord(snapshot, record)) continue;
            snapshot.run_config_json = if (record.run_config_json) |config| try scratch.dupe(u8, config) else null;
            snapshot.endpoint_json = if (record.endpoint_json) |nodes| try scratch.dupe(u8, nodes) else null;
            count += 1;
        }
    }
    try list.appendSlice(allocator, "[\n");
    for (0..count) |i| {
        const slot_idx = if (i < live_count) (start_slot + i) % jobs.MAX_JOBS else i;
        const j = &jobs_snapshot[slot_idx];
        // P1-5: 转义用户输入字段防 JSON 注入
        const escaped_id = try escapeJsonString(allocator, j.id());
        defer allocator.free(escaped_id);
        const escaped_project = try escapeJsonString(allocator, j.project());
        defer allocator.free(escaped_project);
        const escaped_url = try escapeJsonString(allocator, j.targetUrl());
        defer allocator.free(escaped_url);
        const escaped_scenario = try escapeJsonString(allocator, j.scenario());
        defer allocator.free(escaped_scenario);
        const escaped_protocol = try escapeJsonString(allocator, j.protocol());
        defer allocator.free(escaped_protocol);
        const escaped_reason = try escapeJsonString(allocator, j.validityReason());
        defer allocator.free(escaped_reason);
        const legacy_endpoints = if (j.run_config_json == null) if (j.endpoint_json) |detail| try legacyEndpointIds(scratch, detail) else "[]" else "[]";
        const pinned = for (baseline_records) |record| {
            if (std.mem.eql(u8, j.id(), record.job_id)) break true;
        } else false;
        const item_str = try std.fmt.allocPrint(allocator,
            \\  {{
            \\    "job_id": "{s}",
            \\    "project": "{s}",
            \\    "target_url": "{s}",
            \\    "scenario": "{s}",
            \\    "protocol": "{s}",
            \\    "concurrency": {d},
            \\    "duration_s": {d:.1},
            \\    "created_at_s": {d},
            \\    "status": "{s}",
            \\    "sla_pass": {any},
            \\    "soak_verdict": {s},
            \\    "overall_sla_pass": {s},
            \\    "sample_valid": {s},
            \\    "validity_reason": "{s}",
            \\    "qps": {d:.1},
            \\    "p50_ms": {d:.2},
            \\    "p99_ms": {d:.2},
            \\    "error_rate_pct": {d:.2},
            \\    "run_config": {s},
            \\    "legacy_endpoint_ids": {s},
            \\    "baseline_pinned": {any},
            \\    "archived_only": {any},
            \\    "errors": {d}
            \\  }}{s}
            \\
        , .{
            escaped_id,
            escaped_project,
            escaped_url,
            escaped_scenario,
            escaped_protocol,
            j.concurrency,
            j.duration_s,
            j.created_at_s,
            j.status.asString(),
            j.sla_pass,
            soakVerdictJson(j.soak_verdict),
            sampleValidity(j.overall_sla_pass),
            if (j.sample_valid) |valid| (if (valid) "true" else "false") else "null",
            escaped_reason,
            j.qps,
            j.p50_ms,
            j.p99_ms,
            j.error_rate_pct,
            j.run_config_json orelse "null",
            legacy_endpoints,
            pinned,
            i >= live_count,
            j.errors,
            if (i + 1 < count) "," else "",
        });
        defer allocator.free(item_str);
        try list.appendSlice(allocator, item_str);
    }
    try list.appendSlice(allocator, "]\n");

    try sendJsonResponse(fd, 200, list.items);
}

fn legacyEndpointIds(allocator: std.mem.Allocator, detail: []const u8) ![]const u8 {
    const Node = struct { host: []const u8, bind_ip: []const u8 };
    const nodes = std.json.parseFromSliceLeaky([]const Node, allocator, detail, .{
        .ignore_unknown_fields = true,
    }) catch return "[]";
    const ids = try allocator.alloc([]const u8, nodes.len);
    for (nodes, ids) |node, *id| {
        id.* = if (std.mem.eql(u8, node.host, "local"))
            "local"
        else
            try std.fmt.allocPrint(allocator, "endpoint:{s}@{s}", .{ node.host, node.bind_ip });
    }
    return std.json.Stringify.valueAlloc(allocator, ids, .{});
}

pub fn handleJobDetailRoute(allocator: std.mem.Allocator, fd: c_int, path: []const u8) !void {
    var prefix_len: usize = 0;
    if (std.mem.startsWith(u8, path, "/api/v1/jobs/")) {
        prefix_len = 13;
    } else if (std.mem.startsWith(u8, path, "/api/jobs/")) {
        prefix_len = 10;
    } else return sendNotFound(fd);

    const sub = path[prefix_len..];
    if (std.mem.endsWith(u8, sub, "/evidence")) {
        const id = sub[0 .. sub.len - "/evidence".len];
        const body = (try copyJobJson(allocator, id, .evidence)) orelse return sendNotFound(fd);
        defer allocator.free(body);
        return sendJsonResponse(fd, 200, body);
    }
    var id_end = sub.len;
    var is_md = false;
    var is_html = false;
    var is_metrics = false;

    if (std.mem.indexOf(u8, sub, "/summary.md")) |idx| {
        id_end = idx;
        is_md = true;
    } else if (std.mem.indexOf(u8, sub, "/report.html")) |idx| {
        id_end = idx;
        is_html = true;
    } else if (std.mem.indexOf(u8, sub, "/metrics")) |idx| {
        id_end = idx;
        is_metrics = true;
    }

    if (std.mem.endsWith(u8, sub, "/endpoints")) {
        const id = sub[0 .. sub.len - "/endpoints".len];
        return sendJobEndpoints(allocator, fd, id);
    }
    if (std.mem.endsWith(u8, sub, "/soak")) {
        const id = sub[0 .. sub.len - "/soak".len];
        const report = (try copyJobJson(allocator, id, .soak)) orelse return sendNotFound(fd);
        defer allocator.free(report);
        return sendJsonResponse(fd, 200, report);
    }
    const req_id = sub[0..id_end];

    var evidence_arena = std.heap.ArenaAllocator.init(allocator);
    defer evidence_arena.deinit();
    const scratch = evidence_arena.allocator();
    const job = (try jobs.snapshotJob(scratch, req_id)) orelse return sendNotFound(fd);
    const evidence = if (is_md or is_html) try jobEvidenceJson(scratch, &job) else null;
    const soak_source = job.soak_json;

    const stability = if (is_md or is_html) try exportStability(evidence_arena.allocator(), job, soak_source) else null;

    if (is_md) {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        var agg = job.reportMetrics();
        const meta = report_mod.ReportMetadata{
            .title = job.project(),
            .target_url = job.targetUrl(),
            .proto = job.protocol(),
            .concurrency = job.concurrency,
            .duration_s = job.duration_s,
            .sla_pass = job.sla_pass,
            .stability = stability,
            .evidence_json = evidence,
        };
        try report_mod.markdown.writeRunMarkdown(&bw, meta, &agg);
        var header_buf: [256]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/markdown; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{bw.list.items.len});
        try http_util.sendResponseBytes(fd, header);
        try http_util.sendResponseBytes(fd, bw.list.items);
        return;
    } else if (is_html) {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        var agg = job.reportMetrics();
        const meta = report_mod.ReportMetadata{
            .title = job.project(),
            .target_url = job.targetUrl(),
            .proto = job.protocol(),
            .concurrency = job.concurrency,
            .duration_s = job.duration_s,
            .sla_pass = job.sla_pass,
            .stability = stability,
            .evidence_json = evidence,
        };
        try report_mod.html.writeRunHtml(&bw, meta, &agg);
        try sendHtmlResponse(fd, bw.list.items, false);
        return;
    } else if (is_metrics) {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        var agg = job.reportMetrics();
        const meta = report_mod.ReportMetadata{
            .title = job.project(),
            .target_url = job.targetUrl(),
            .proto = job.protocol(),
            .concurrency = job.concurrency,
            .duration_s = job.duration_s,
            .sla_pass = job.sla_pass,
        };
        try report_mod.prometheus.writeRunPrometheus(&bw, meta, &agg);
        var header_buf: [256]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{bw.list.items.len});
        try http_util.sendResponseBytes(fd, header);
        try http_util.sendResponseBytes(fd, bw.list.items);
        return;
    }

    var json_buf: [4096]u8 = undefined;
    // P1-5: 转义用户输入字段防 JSON 注入
    const escaped_jid = try escapeJsonString(allocator, job.id());
    defer allocator.free(escaped_jid);
    const escaped_jproject = try escapeJsonString(allocator, job.project());
    defer allocator.free(escaped_jproject);
    const escaped_jurl = try escapeJsonString(allocator, job.targetUrl());
    defer allocator.free(escaped_jurl);
    const escaped_jscenario = try escapeJsonString(allocator, job.scenario());
    defer allocator.free(escaped_jscenario);
    const reason = try escapeJsonString(allocator, job.validityReason());
    defer allocator.free(reason);
    const protocol = try escapeJsonString(allocator, job.protocol());
    defer allocator.free(protocol);
    const json_str = try std.fmt.bufPrint(&json_buf,
        \\{{
        \\  "job_id": "{s}",
        \\  "project": "{s}",
        \\  "target_url": "{s}",
        \\  "scenario": "{s}",
        \\  "protocol": "{s}",
        \\  "concurrency": {d},
        \\  "duration_s": {d:.1},
        \\  "status": "{s}",
        \\  "sla_pass": {any},
        \\  "soak_verdict": {s},
        \\  "overall_sla_pass": {s},
        \\  "sample_valid": {s},
        \\  "validity_reason": "{s}",
        \\  "sla_verdict": "{s}",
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
        escaped_jid,
        escaped_jproject,
        escaped_jurl,
        escaped_jscenario,
        protocol,
        job.concurrency,
        job.duration_s,
        job.status.asString(),
        job.sla_pass,
        soakVerdictJson(job.soak_verdict),
        sampleValidity(job.overall_sla_pass),
        sampleValidity(job.sample_valid),
        reason,
        if (job.sla_pass) "PASS" else "FAIL",
        job.qps,
        job.p50_ms,
        job.p90_ms,
        job.p99_ms,
        job.errors,
        job.error_rate_pct,
        job.mb_s,
        job.total_requests,
        escaped_jid,
        escaped_jid,
        escaped_jid,
    });

    try sendJsonResponse(fd, 200, json_str);
}

fn sendJobEndpoints(allocator: std.mem.Allocator, fd: c_int, id: []const u8) !void {
    const body = (try copyJobJson(allocator, id, .endpoints)) orelse return sendNotFound(fd);
    defer allocator.free(body);
    try sendJsonResponse(fd, 200, body);
}

fn exportStability(allocator: std.mem.Allocator, job: BenchmarkJob, source: ?[]const u8) !?report_mod.Stability {
    const verdict = job.soak_verdict orelse return null;
    var stability: report_mod.Stability = .{
        .verdict = @tagName(verdict),
        .overall_sla_pass = job.overall_sla_pass orelse false,
        .evidence_incomplete = verdict == .INCOMPLETE,
    };
    if (source) |json| {
        const Evidence = struct {
            incomplete: bool = false,
            cluster_first_failure: ?report_mod.Stability.Breach = null,
            endpoints: []const report_mod.Stability.Endpoint = &.{},
        };
        const evidence = try std.json.parseFromSliceLeaky(Evidence, allocator, json, .{ .ignore_unknown_fields = true });
        stability.evidence_incomplete = evidence.incomplete;
        stability.cluster_first_failure = evidence.cluster_first_failure;
        stability.endpoints = evidence.endpoints;
    }
    return stability;
}

fn jobEvidenceJson(allocator: std.mem.Allocator, job: *const BenchmarkJob) ![]u8 {
    const evidence = try std.json.Stringify.valueAlloc(allocator, .{
        .status = job.status,
        .sample_valid = job.sample_valid,
        .validity_reason = job.validityReason(),
        .sla_pass = if (job.sample_valid == true) job.overall_sla_pass orelse job.sla_pass else null,
        .soak_verdict = job.soak_verdict,
        .report = if (job.last_agg) |agg| .{
            .duration_s = agg.duration_s,
            .target_rate_qps = agg.target_rate_qps,
            .requests_sent = agg.requests_sent,
            .requests_completed = agg.requests_completed,
            .requests_failed = agg.requests_failed,
            .requests_drained_completed = agg.requests_drained_completed,
            .requests_drained_failed = agg.requests_drained_failed,
            .requests_drained_non_2xx = agg.requests_drained_non_2xx,
            .requests_aborted_at_stop = agg.requests_aborted_at_stop,
            .requests_inflight = agg.requests_inflight,
            .errors_connect = agg.errors_connect,
            .errors_timeout = agg.errors_timeout,
            .errors_read_write = agg.errors_read_write,
            .client_samples = agg.client_samples,
            .client_softnet_drops = agg.client_softnet_drops,
            .client_saturation = agg.client_saturation,
            .generator = agg.generator,
        } else null,
    }, .{});
    defer allocator.free(evidence);
    return std.fmt.allocPrint(allocator, "{{\"evidence\":{s},\"nodes\":{s},\"run_config\":{s}}}", .{
        evidence, job.endpoint_json orelse "null", job.run_config_json orelse "null",
    });
}

fn copyJobJson(allocator: std.mem.Allocator, id: []const u8, field: enum { endpoints, run_config, soak, evidence }) !?[]u8 {
    if (field == .soak) {
        const state = &jobs.global_ui_state;
        state.lock.lock();
        defer state.lock.unlock();
        if (state.running) {
            if (state.latestJob()) |current| {
                if (std.mem.eql(u8, current.id(), id)) {
                    if (state.soak) |*tracker| return try tracker.toJson(allocator);
                }
            }
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const job = (try jobs.snapshotJob(arena.allocator(), id)) orelse return null;
    const value = switch (field) {
        .endpoints => job.endpoint_json,
        .run_config => job.run_config_json,
        .evidence => return try jobEvidenceJson(allocator, &job),
        .soak => job.soak_json,
    };
    return try allocator.dupe(u8, value orelse "null");
}

fn requestJobStop(id: ?[]const u8) bool {
    jobs.global_ui_state.lock.lock();
    defer jobs.global_ui_state.lock.unlock();
    if (!jobs.global_ui_state.running) return false;
    const job = jobs.global_ui_state.latestJob() orelse return false;
    if (id) |requested|
        if (!std.mem.eql(u8, requested, job.id())) return false;
    jobs.global_ui_state.stop_requested.store(true, .release);
    return true;
}

fn sampleValidity(valid: ?bool) []const u8 {
    return if (valid) |value| (if (value) "true" else "false") else "null";
}

fn soakVerdictJson(verdict: @FieldType(BenchmarkJob, "soak_verdict")) []const u8 {
    return switch (verdict orelse return "null") {
        .PASS => "\"PASS\"",
        .FAIL => "\"FAIL\"",
        .INCOMPLETE => "\"INCOMPLETE\"",
    };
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

fn sendScenarioPresets(allocator: std.mem.Allocator, fd: c_int) !void {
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

fn handleJobImport(allocator: std.mem.Allocator, fd: c_int, req: []const u8) !void {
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

fn handleJobRerun(allocator: std.mem.Allocator, fd: c_int, id: []const u8) !void {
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

pub fn sendExportResponse(allocator: std.mem.Allocator, fd: c_int, path: []const u8) !void {
    jobs.global_ui_state.lock.lock();
    const job = if (jobs.global_ui_state.latestJob()) |last| last.* else null;
    jobs.global_ui_state.lock.unlock();

    const snapshot = job orelse BenchmarkJob{};
    var agg = snapshot.reportMetrics();
    const meta = report_mod.ReportMetadata{
        .title = if (job != null) snapshot.project() else "ZLBench WebUI Live Report",
        .target_url = snapshot.targetUrl(),
        .proto = snapshot.protocol(),
        .concurrency = snapshot.concurrency,
        .duration_s = agg.duration_s,
        .sla_pass = snapshot.sla_pass,
    };

    if (std.mem.indexOf(u8, path, "prom") != null or std.mem.indexOf(u8, path, "metrics") != null) {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        try report_mod.prometheus.writeRunPrometheus(&bw, meta, &agg);
        var header_buf: [256]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{bw.list.items.len});
        try http_util.sendResponseBytes(fd, header);
        try http_util.sendResponseBytes(fd, bw.list.items);
    } else {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        try report_mod.html.writeRunHtml(&bw, meta, &agg);
        try sendHtmlResponse(fd, bw.list.items, false);
    }
}
