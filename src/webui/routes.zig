const std = @import("std");
pub const static = @import("static.zig");
pub const runner = @import("../scenarios/runner.zig");
pub const cluster = @import("../orchestrator/cluster.zig");
pub const report_mod = @import("../report/report.zig");
pub const metrics_mod = @import("../stats/metrics.zig");
pub const time = @import("../stats/time.zig");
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
const prepareConfigForUrl = jobs.prepareConfigForUrl;
const putFixedField = jobs.putFixedField;
const runAsyncJobWorker = jobs.runAsyncJobWorker;
const sendHtmlResponse = http_util.sendHtmlResponse;
const sendJsonResponse = http_util.sendJsonResponse;
const sendNotFound = http_util.sendNotFound;
const sendStaticFileResponse = http_util.sendStaticFileResponse;
const targetRejection = jobs.targetRejection;
/// 线程入口：处理完客户端后递减并发计数器
pub fn handleClientThread(allocator: std.mem.Allocator, fd: c_int) void {
    defer _ = http_util.g_concurrent_requests.fetchSub(1, .release);
    // fd 所有权默认在本线程；阻塞式 CI 路径会把 fd 交给更深层工作线程，
    // 此时 handleClient 会把 fd_owned 置 false —— 否则这里一关，工作线程只能写出空响应。
    var fd_owned = true;
    defer {
        if (fd_owned) _ = c.close(fd);
    }
    handleClient(allocator, fd, &fd_owned) catch |err| {
        std.debug.print("WebUI API error: {any}\n", .{err});
    };
}

pub fn handleClient(allocator: std.mem.Allocator, fd: c_int, fd_owned: *bool) !void {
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

    // 路由分发
    if (std.mem.eql(u8, method, "GET") or std.mem.eql(u8, method, "HEAD")) {
        const is_head = std.mem.eql(u8, method, "HEAD");
        if (std.mem.eql(u8, raw_path, "/") or std.mem.eql(u8, raw_path, "/index.html")) {
            // 优先从文件系统读取 HTML（支持热更新），失败时回退到嵌入版本
            const html = loadHtmlFromAssets(allocator);
            defer if (html.ptr != static.INDEX_HTML.ptr) allocator.free(html);
            try sendHtmlResponse(fd, html, is_head);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/assets/")) {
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
        } else if (std.mem.eql(u8, raw_path, "/api/cluster/nodes") or std.mem.eql(u8, raw_path, "/api/cluster")) {
            try sendClusterNodesJson(allocator, fd);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/v1/jobs") or std.mem.eql(u8, raw_path, "/api/jobs")) {
            // 序列化失败（如 OOM）必须回显式 500，禁止静默回 0 字节。
            sendJobListJson(allocator, fd) catch |err| {
                std.debug.print("WebUI job list error: {any}\n", .{err});
                sendJsonResponse(fd, 500, "{\"status\":\"error\",\"message\":\"job list serialization failed\"}") catch {};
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
        if (std.mem.startsWith(u8, raw_path, "/api/v1/benchmark") or std.mem.startsWith(u8, raw_path, "/api/benchmark")) {
            // CI/CD 核心：阻塞式同步测试出口 (SLA PASS=200, FAIL=412)
            // 引擎在压测时长内保持运行 —— 必须移出 accept 线程，否则会阻塞所有其它请求。
            const req_clone = try allocator.dupe(u8, req);
            errdefer allocator.free(req_clone);
            _ = std.Thread.spawn(.{}, runBlockingBenchmarkThread, .{ allocator, fd, req_clone }) catch {
                allocator.free(req_clone);
                try sendJsonResponse(fd, 500, "{\"status\":\"error\",\"message\":\"failed to spawn worker\"}");
                return;
            };
            fd_owned.* = false; // fd 所有权移交给工作线程
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/v1/jobs") or std.mem.startsWith(u8, raw_path, "/api/jobs")) {
            // CI/CD 核心：异步 Job 提交出口
            try handleAsyncJobSubmit(allocator, fd, req);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/start")) {
            try handleAsyncJobSubmit(allocator, fd, req);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/stop")) {
            jobs.global_ui_state.lock.lock();
            jobs.global_ui_state.stop_requested = true;
            jobs.global_ui_state.lock.unlock();
            try sendJsonResponse(fd, 200, "{\"status\":\"ok\",\"message\":\"Stop requested\"}");
            return;
        }
    }

    try sendNotFound(fd);
}

/// 返回配置的集群节点列表 JSON，供前端渲染节点选择复选框
pub fn sendClusterNodesJson(allocator: std.mem.Allocator, fd: c_int) !void {
    const zl_cfg = http_util.g_zl_cfg orelse {
        try sendJsonResponse(fd, 200, "{\"nodes\":[]}");
        return;
    };
    const endpoints = try zl_cfg.cluster.getEndpoints(allocator);
    defer allocator.free(endpoints);

    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(allocator);
    try list.appendSlice(allocator, "{\"nodes\":[");
    for (endpoints, 0..) |ep, idx| {
        if (idx > 0) try list.appendSlice(allocator, ",");
        var item_buf: [256]u8 = undefined;
        const item = try std.fmt.bufPrint(&item_buf, "{{\"ssh_host\":\"{s}\",\"bind_ip\":\"{s}\"}}", .{ ep.ssh_host, ep.bind_ip });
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
    while (true) {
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

            if (jobs.global_ui_state.job_count > 0) {
                const last_job = &jobs.global_ui_state.jobs[jobs.global_ui_state.job_count - 1];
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
    _ = allocator;
    var json_buf: [1024]u8 = undefined;
    var json_str: []const u8 = "";

    // 锁内只做共享状态读取 + JSON 格式化（纯 CPU，无阻塞）；
    // 阻塞式 c.send 移到解锁之后，慢客户端不再占用全局锁。
    {
        jobs.global_ui_state.lock.lock();
        defer jobs.global_ui_state.lock.unlock();

        var active_qps: f64 = 0.0;
        var active_p50: f64 = 0.0;
        var active_p99: f64 = 0.0;
        var active_conns: usize = 0;
        var active_errors: u64 = 0;
        var active_dur: f64 = 0.0;
        var active_elapsed: f64 = 0.0;

        if (jobs.global_ui_state.job_count > 0) {
            const last_job = &jobs.global_ui_state.jobs[jobs.global_ui_state.job_count - 1];
            active_qps = last_job.qps;
            active_p50 = last_job.p50_ms;
            active_p99 = last_job.p99_ms;
            active_conns = last_job.concurrency;
            active_errors = last_job.errors;
            active_dur = last_job.duration_s;
            active_elapsed = last_job.elapsed_s;
        }

        const running = jobs.global_ui_state.running;
        const total_jobs = jobs.global_ui_state.job_count;

        json_str = try std.fmt.bufPrint(&json_buf,
            \\{{
            \\  "running": {any},
            \\  "qps": {d:.2},
            \\  "mb_s": 0.0,
            \\  "p50_ms": {d:.2},
            \\  "p99_ms": {d:.2},
            \\  "concurrency": {d},
            \\  "knee_conns": {d},
            \\  "errors": {d},
            \\  "error_rate": 0.0,
            \\  "elapsed_s": {d:.1},
            \\  "total_duration_s": {d:.1},
            \\  "total_jobs": {d}
            \\}}
        , .{
            running,
            active_qps,
            active_p50,
            active_p99,
            active_conns,
            active_conns,
            active_errors,
            active_elapsed,
            active_dur,
            total_jobs,
        });
    }

    try sendJsonResponse(fd, 200, json_str);
}

pub fn sendJobListJson(allocator: std.mem.Allocator, fd: c_int) !void {
    // 动态缓冲：单条含最长 256B 的 target_url，MAX_JOBS=32 时总长可超 16KB；
    // 原先 8KB 定长缓冲写满后整条响应丢失（error.NoSpaceLeft），故按实际长度扩容。
    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(allocator);

    // 锁内把共享 job 数据序列化（纯 CPU，无阻塞 I/O）；解锁后再发送响应。
    {
        jobs.global_ui_state.lock.lock();
        defer jobs.global_ui_state.lock.unlock();

        try list.appendSlice(allocator, "[\n");

        const count = jobs.global_ui_state.job_count;
        for (0..count) |i| {
            const j = &jobs.global_ui_state.jobs[i];
            // P1-5: 转义用户输入字段防 JSON 注入
            const escaped_id = try escapeJsonString(allocator, j.id());
            defer allocator.free(escaped_id);
            const escaped_project = try escapeJsonString(allocator, j.project());
            defer allocator.free(escaped_project);
            const escaped_url = try escapeJsonString(allocator, j.targetUrl());
            defer allocator.free(escaped_url);
            const escaped_scenario = try escapeJsonString(allocator, j.scenario());
            defer allocator.free(escaped_scenario);
            const item_str = try std.fmt.allocPrint(allocator,
                \\  {{
                \\    "job_id": "{s}",
                \\    "project": "{s}",
                \\    "target_url": "{s}",
                \\    "scenario": "{s}",
                \\    "concurrency": {d},
                \\    "duration_s": {d:.1},
                \\    "status": "{s}",
                \\    "sla_pass": {any},
                \\    "qps": {d:.1},
                \\    "p50_ms": {d:.2},
                \\    "p99_ms": {d:.2},
                \\    "errors": {d}
                \\  }}{s}
                \\
            , .{
                escaped_id,
                escaped_project,
                escaped_url,
                escaped_scenario,
                j.concurrency,
                j.duration_s,
                j.status.asString(),
                j.sla_pass,
                j.qps,
                j.p50_ms,
                j.p99_ms,
                j.errors,
                if (i + 1 < count) "," else "",
            });
            defer allocator.free(item_str);
            try list.appendSlice(allocator, item_str);
        }
        try list.appendSlice(allocator, "]\n");
    }

    try sendJsonResponse(fd, 200, list.items);
}

pub fn handleJobDetailRoute(allocator: std.mem.Allocator, fd: c_int, path: []const u8) !void {
    var prefix_len: usize = 0;
    if (std.mem.startsWith(u8, path, "/api/v1/jobs/")) {
        prefix_len = 13;
    } else if (std.mem.startsWith(u8, path, "/api/jobs/")) {
        prefix_len = 10;
    } else return sendNotFound(fd);

    const sub = path[prefix_len..];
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

    const req_id = sub[0..id_end];

    jobs.global_ui_state.lock.lock();
    var maybe_job: ?BenchmarkJob = null;
    for (0..jobs.global_ui_state.job_count) |i| {
        if (std.mem.eql(u8, jobs.global_ui_state.jobs[i].id(), req_id)) {
            maybe_job = jobs.global_ui_state.jobs[i];
            break;
        }
    }
    jobs.global_ui_state.lock.unlock();

    const job = maybe_job orelse return sendNotFound(fd);

    if (is_md) {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        var agg = job.last_agg orelse metrics_mod.AggregatedMetrics{};
        const meta = report_mod.ReportMetadata{
            .title = job.project(),
            .target_url = job.targetUrl(),
            .proto = "HTTP/1.1",
            .concurrency = job.concurrency,
            .duration_s = job.duration_s,
            .sla_pass = job.sla_pass,
        };
        try report_mod.markdown.writeRunMarkdown(&bw, meta, &agg);
        var header_buf: [256]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/markdown; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{bw.list.items.len});
        _ = c.send(fd, header.ptr, header.len, 0);
        _ = c.send(fd, bw.list.items.ptr, bw.list.items.len, 0);
        return;
    } else if (is_html) {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        var agg = job.last_agg orelse metrics_mod.AggregatedMetrics{};
        const meta = report_mod.ReportMetadata{
            .title = job.project(),
            .target_url = job.targetUrl(),
            .proto = "HTTP/1.1",
            .concurrency = job.concurrency,
            .duration_s = job.duration_s,
            .sla_pass = job.sla_pass,
        };
        try report_mod.html.writeRunHtml(&bw, meta, &agg);
        try sendHtmlResponse(fd, bw.list.items, false);
        return;
    } else if (is_metrics) {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        var agg = job.last_agg orelse metrics_mod.AggregatedMetrics{};
        const meta = report_mod.ReportMetadata{
            .title = job.project(),
            .target_url = job.targetUrl(),
            .proto = "HTTP/1.1",
            .concurrency = job.concurrency,
            .duration_s = job.duration_s,
            .sla_pass = job.sla_pass,
        };
        try report_mod.prometheus.writeRunPrometheus(&bw, meta, &agg);
        var header_buf: [256]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{bw.list.items.len});
        _ = c.send(fd, header.ptr, header.len, 0);
        _ = c.send(fd, bw.list.items.ptr, bw.list.items.len, 0);
        return;
    }

    var json_buf: [2048]u8 = undefined;
    // P1-5: 转义用户输入字段防 JSON 注入
    const escaped_jid = try escapeJsonString(allocator, job.id());
    defer allocator.free(escaped_jid);
    const escaped_jproject = try escapeJsonString(allocator, job.project());
    defer allocator.free(escaped_jproject);
    const escaped_jurl = try escapeJsonString(allocator, job.targetUrl());
    defer allocator.free(escaped_jurl);
    const escaped_jscenario = try escapeJsonString(allocator, job.scenario());
    defer allocator.free(escaped_jscenario);
    const json_str = try std.fmt.bufPrint(&json_buf,
        \\{{
        \\  "job_id": "{s}",
        \\  "project": "{s}",
        \\  "target_url": "{s}",
        \\  "scenario": "{s}",
        \\  "concurrency": {d},
        \\  "duration_s": {d:.1},
        \\  "status": "{s}",
        \\  "sla_pass": {any},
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
        job.concurrency,
        job.duration_s,
        job.status.asString(),
        job.sla_pass,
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

/// CI/CD 核心出口：阻塞式同步测试 (SLA PASS -> HTTP 200, SLA FAIL -> HTTP 412)
/// 线程入口：完整持有 fd，负责执行阻塞式压测、写回响应并关闭连接
/// CI/CD 核心出口：阻塞式同步测试 (SLA PASS -> HTTP 200, SLA FAIL -> HTTP 412)
/// 线程入口：完整持有 fd，负责执行阻塞式压测、写回响应并关闭连接
pub fn runBlockingBenchmarkThread(allocator: std.mem.Allocator, fd: c_int, req: []const u8) void {
    defer allocator.free(req);
    defer _ = c.close(fd);
    serveBlockingBenchmark(allocator, fd, req) catch |err| {
        std.debug.print("WebUI blocking api error: {any}\n", .{err});
    };
}

/// P3-6: 落库前先校验字段不超过 BenchmarkJob 定长缓冲容量，
/// 避免 target_url/project/scenario 被静默截断致报表与实际压测目标不一致（fail-closed）。
/// 写入定长槽：超长返回 false，调用方必须拒绝该 job 而不是静默截断
/// （评审 P3-14）——被截断的 job_id / target_url 会让 GET /api/jobs/<id> 与审计记录对不上号。
pub fn serveBlockingBenchmark(allocator: std.mem.Allocator, fd: c_int, req: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const job_spec = parseJobSpecFromHttp(arena.allocator(), req);
    if (job_spec.target_url.len == 0) {
        try sendJsonResponse(fd, 400, "{\"status\":\"error\",\"message\":\"target_url (or url) is required\"}");
        return;
    }
    if (jobSpecTooLong(job_spec)) |field| {
        var ebuf: [160]u8 = undefined;
        const emsg = std.fmt.bufPrint(&ebuf, "{{\"status\":\"error\",\"message\":\"field exceeds storage limit: {s}\"}}", .{field}) catch
            "{{\"status\":\"error\",\"message\":\"field exceeds storage limit\"}}";
        try sendJsonResponse(fd, 400, emsg);
        return;
    }
    if (targetRejection(job_spec.target_url)) |reason| {
        var ebuf: [256]u8 = undefined;
        const emsg = std.fmt.bufPrint(&ebuf, "{{\"status\":\"error\",\"message\":\"target rejected: {s}\"}}", .{reason}) catch
            "{{\"status\":\"error\",\"message\":\"target rejected\"}}";
        try sendJsonResponse(fd, 400, emsg);
        return;
    }

    var raw_cfg = prepareConfigForUrl(allocator, job_spec.target_url, job_spec.concurrency, job_spec.duration_s) catch {
        try sendJsonResponse(fd, 400, "{\"status\":\"error\",\"message\":\"Invalid target_url\"}");
        return;
    };
    defer raw_cfg.deinit(allocator);

    const agg = runner.runEngine(allocator, raw_cfg, true) catch {
        try sendJsonResponse(fd, 500, "{\"status\":\"error\",\"message\":\"Engine execution failed\"}");
        return;
    };

    const p50_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0 else 0.0;
    const p90_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(90.0))) / 1_000_000.0 else 0.0;
    const p99_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0 else 0.0;
    const err_count = agg.requests_failed + agg.errors_connect + agg.errors_timeout;
    const total_reqs = agg.requests_completed + err_count;
    const error_rate_pct = if (total_reqs > 0) (@as(f64, @floatFromInt(err_count)) * 100.0) / @as(f64, @floatFromInt(total_reqs)) else 0.0;

    // SLA 判定
    const sla_pass = (agg.requests_completed > 0) and
        (agg.qps >= job_spec.min_qps) and
        (p99_ms <= job_spec.max_p99_ms) and
        (error_rate_pct <= job_spec.max_error_rate);

    // 记录到全局历史队列
    jobs.global_ui_state.lock.lock();
    const job_num = jobs.global_ui_state.next_id;
    jobs.global_ui_state.next_id += 1;
    const slot = jobs.global_ui_state.job_count % MAX_JOBS;
    var j = &jobs.global_ui_state.jobs[slot];
    if (jobs.global_ui_state.job_count < MAX_JOBS) jobs.global_ui_state.job_count += 1;

    var id_buf: [32]u8 = undefined;
    const id_str = std.fmt.bufPrint(&id_buf, "job-{d}", .{job_num}) catch "job-0";
    if (!putFixedField(&j.job_id_buf, &j.job_id_len, id_str) or
        !putFixedField(&j.project_buf, &j.project_len, job_spec.project) or
        !putFixedField(&j.target_url_buf, &j.target_url_len, job_spec.target_url) or
        !putFixedField(&j.scenario_buf, &j.scenario_len, job_spec.scenario))
    {
        jobs.global_ui_state.lock.unlock();
        try sendJsonResponse(fd, 500, "{{\"status\":\"error\",\"message\":\"job field exceeds fixed storage (refused, not truncated)\"}}");
        return;
    }

    j.concurrency = job_spec.concurrency;
    j.duration_s = job_spec.duration_s;
    j.max_p99_ms = job_spec.max_p99_ms;
    j.min_qps = job_spec.min_qps;
    j.max_error_rate = job_spec.max_error_rate;
    j.status = .COMPLETED;
    j.sla_pass = sla_pass;
    j.qps = agg.qps;
    j.mb_s = agg.throughput_mb_s;
    j.p50_ms = p50_ms;
    j.p90_ms = p90_ms;
    j.p99_ms = p99_ms;
    j.errors = err_count;
    j.error_rate_pct = error_rate_pct;
    j.total_requests = total_reqs;
    j.last_agg = agg;
    j.created_at_s = nowSec();
    persistJobLocked(j);
    jobs.global_ui_state.lock.unlock();

    var json_buf: [2048]u8 = undefined;
    const json_str = try std.fmt.bufPrint(&json_buf,
        \\{{
        \\  "status": "COMPLETED",
        \\  "job_id": "{s}",
        \\  "project": "{s}",
        \\  "target_url": "{s}",
        \\  "sla_pass": {any},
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
        id_str,
        job_spec.project,
        job_spec.target_url,
        sla_pass,
        if (sla_pass) "PASS" else "FAIL",
        if (sla_pass) @as(i32, 0) else @as(i32, 2),
        agg.qps,
        p50_ms,
        p90_ms,
        p99_ms,
        err_count,
        error_rate_pct,
        agg.throughput_mb_s,
        total_reqs,
        id_str,
        id_str,
        id_str,
    });

    const http_status: u16 = if (sla_pass) 200 else 412;
    try sendJsonResponse(fd, http_status, json_str);
}

pub fn handleAsyncJobSubmit(allocator: std.mem.Allocator, fd: c_int, req: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const job_spec = parseJobSpecFromHttp(arena.allocator(), req);
    if (job_spec.target_url.len == 0) {
        try sendJsonResponse(fd, 400, "{\"status\":\"error\",\"message\":\"target_url (or url) is required\"}");
        return;
    }
    if (jobSpecTooLong(job_spec)) |field| {
        var ebuf: [160]u8 = undefined;
        const emsg = std.fmt.bufPrint(&ebuf, "{{\"status\":\"error\",\"message\":\"field exceeds storage limit: {s}\"}}", .{field}) catch
            "{{\"status\":\"error\",\"message\":\"field exceeds storage limit\"}}";
        try sendJsonResponse(fd, 400, emsg);
        return;
    }
    if (targetRejection(job_spec.target_url)) |reason| {
        var ebuf: [256]u8 = undefined;
        const emsg = std.fmt.bufPrint(&ebuf, "{{\"status\":\"error\",\"message\":\"target rejected: {s}\"}}", .{reason}) catch
            "{{\"status\":\"error\",\"message\":\"target rejected\"}}";
        try sendJsonResponse(fd, 400, emsg);
        return;
    }

    jobs.global_ui_state.lock.lock();
    if (jobs.global_ui_state.running) {
        jobs.global_ui_state.lock.unlock();
        try sendJsonResponse(fd, 429, "{\"status\":\"error\",\"message\":\"Another benchmark is already running\"}");
        return;
    }

    const job_num = jobs.global_ui_state.next_id;
    jobs.global_ui_state.next_id += 1;
    const slot = jobs.global_ui_state.job_count % MAX_JOBS;
    var j = &jobs.global_ui_state.jobs[slot];
    if (jobs.global_ui_state.job_count < MAX_JOBS) jobs.global_ui_state.job_count += 1;

    var id_buf: [32]u8 = undefined;
    const id_str = std.fmt.bufPrint(&id_buf, "job-{d}", .{job_num}) catch "job-0";
    if (!putFixedField(&j.job_id_buf, &j.job_id_len, id_str) or
        !putFixedField(&j.project_buf, &j.project_len, job_spec.project) or
        !putFixedField(&j.target_url_buf, &j.target_url_len, job_spec.target_url) or
        !putFixedField(&j.scenario_buf, &j.scenario_len, job_spec.scenario))
    {
        jobs.global_ui_state.lock.unlock();
        try sendJsonResponse(fd, 500, "{{\"status\":\"error\",\"message\":\"job field exceeds fixed storage (refused, not truncated)\"}}");
        return;
    }

    j.concurrency = job_spec.concurrency;
    j.duration_s = job_spec.duration_s;
    j.max_p99_ms = job_spec.max_p99_ms;
    j.min_qps = job_spec.min_qps;
    j.max_error_rate = job_spec.max_error_rate;
    j.status = .RUNNING;
    j.sla_pass = false;
    j.created_at_s = nowSec();
    j.elapsed_s = 0;
    j.last_agg = null;
    // 先落盘再 spawn：进程在子任务起来之前就被杀，历史里也得有这条 RUNNING
    // 记录（重启后会被诚实地标成 FAILED），否则任务凭空消失无从排查。
    persistJobLocked(j);

    jobs.global_ui_state.running = true;
    jobs.global_ui_state.stop_requested = false;
    jobs.global_ui_state.lock.unlock();

    // 关键修复：job_spec.target_url 指向本帧 arena/req_buf，线程稍后读取即悬垂。
    // 必须在 spawn 前把 url 复制到长生命周期堆，由工作线程负责释放。
    const url_owned = allocator.dupe(u8, job_spec.target_url) catch {
        jobs.global_ui_state.lock.lock();
        jobs.global_ui_state.running = false;
        jobs.global_ui_state.jobs[slot].status = .FAILED;
        persistJobLocked(&jobs.global_ui_state.jobs[slot]);
        jobs.global_ui_state.lock.unlock();
        return error.OutOfMemory;
    };

    // 将 nodes 数组也复制到长生命周期堆（线程需要异步读取）
    var nodes_owned: ?[][]const u8 = null;
    if (job_spec.distributed and job_spec.nodes.len > 0) {
        nodes_owned = allocator.alloc([]const u8, job_spec.nodes.len) catch null;
        if (nodes_owned) |owned| {
            var dup_ok = true;
            for (job_spec.nodes, 0..) |n, idx| {
                owned[idx] = allocator.dupe(u8, n) catch {
                    // 释放已 dup 的
                    for (0..idx) |k| allocator.free(owned[k]);
                    dup_ok = false;
                    break;
                };
            }
            if (!dup_ok) {
                allocator.free(owned);
                nodes_owned = null;
            }
        }
    }

    _ = std.Thread.spawn(.{}, runAsyncJobWorker, .{ allocator, slot, url_owned, job_spec.concurrency, job_spec.duration_s, job_spec.max_p99_ms, job_spec.min_qps, job_spec.max_error_rate, job_spec.distributed, nodes_owned }) catch {
        allocator.free(url_owned);
        if (nodes_owned) |owned| {
            for (owned) |n| allocator.free(n);
            allocator.free(owned);
        }
        jobs.global_ui_state.lock.lock();
        jobs.global_ui_state.running = false;
        jobs.global_ui_state.jobs[slot].status = .FAILED;
        persistJobLocked(&jobs.global_ui_state.jobs[slot]);
        jobs.global_ui_state.lock.unlock();
        try sendJsonResponse(fd, 500, "{\"status\":\"error\",\"message\":\"Failed to spawn worker\"}");
        return;
    };

    var resp_buf: [512]u8 = undefined;
    const resp_json = try std.fmt.bufPrint(&resp_buf,
        \\{{
        \\  "status": "ok",
        \\  "job_id": "{s}",
        \\  "project": "{s}",
        \\  "state": "RUNNING",
        \\  "poll_url": "/api/v1/jobs/{s}"
        \\}}
    , .{ id_str, job_spec.project, id_str });

    try sendJsonResponse(fd, 201, resp_json);
}

pub fn sendExportResponse(allocator: std.mem.Allocator, fd: c_int, path: []const u8) !void {
    jobs.global_ui_state.lock.lock();
    var maybe_agg: ?metrics_mod.AggregatedMetrics = null;
    var target_url: []const u8 = "http://192.168.2.148:8080/";
    var project_name: []const u8 = "ZLBench WebUI Live Report";
    if (jobs.global_ui_state.job_count > 0) {
        const last = &jobs.global_ui_state.jobs[jobs.global_ui_state.job_count - 1];
        maybe_agg = last.last_agg;
        target_url = last.targetUrl();
        project_name = last.project();
    }
    jobs.global_ui_state.lock.unlock();

    var agg = maybe_agg orelse metrics_mod.AggregatedMetrics{};
    const meta = report_mod.ReportMetadata{
        .title = project_name,
        .target_url = target_url,
        .proto = "HTTP/1.1",
        .concurrency = agg.concurrency,
        .duration_s = agg.duration_s,
        .sla_pass = agg.requests_failed == 0,
    };

    if (std.mem.indexOf(u8, path, "prom") != null or std.mem.indexOf(u8, path, "metrics") != null) {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        try report_mod.prometheus.writeRunPrometheus(&bw, meta, &agg);
        var header_buf: [256]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{bw.list.items.len});
        _ = c.send(fd, header.ptr, header.len, 0);
        _ = c.send(fd, bw.list.items.ptr, bw.list.items.len, 0);
    } else {
        var bw = report_mod.BufferWriter{ .allocator = allocator };
        defer bw.deinit();
        try report_mod.html.writeRunHtml(&bw, meta, &agg);
        try sendHtmlResponse(fd, bw.list.items, false);
    }
}
