//! WebUI Job/详情/导出路由：任务列表、详情、证据、stop 与报告导出。
// 自 routes.zig 拆分（2026-12-08）：按 job/detail/export 聚合，降低 routes.zig 体积。
const std = @import("std");
const jobs = @import("jobs.zig");
const jobs_baseline = @import("jobs_baseline.zig");
const http_util = @import("http_util.zig");
const report_mod = @import("../report/report.zig");

const BenchmarkJob = jobs.BenchmarkJob;
const escapeJsonString = http_util.escapeJsonString;
const sendHtmlResponse = http_util.sendHtmlResponse;
const sendJsonResponse = http_util.sendJsonResponse;
const sendNotFound = http_util.sendNotFound;

pub fn sampleLatency(ns: u64) ?f64 {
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
    const baseline_records = try jobs_baseline.loadBaselines(scratch);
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
    const job = (try jobs_baseline.snapshotJob(scratch, req_id)) orelse return sendNotFound(fd);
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

pub fn copyJobJson(allocator: std.mem.Allocator, id: []const u8, field: enum { endpoints, run_config, soak, evidence }) !?[]u8 {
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
    const job = (try jobs_baseline.snapshotJob(arena.allocator(), id)) orelse return null;
    const value = switch (field) {
        .endpoints => job.endpoint_json,
        .run_config => job.run_config_json,
        .evidence => return try jobEvidenceJson(allocator, &job),
        .soak => job.soak_json,
    };
    return try allocator.dupe(u8, value orelse "null");
}

pub fn requestJobStop(id: ?[]const u8) bool {
    jobs.global_ui_state.lock.lock();
    defer jobs.global_ui_state.lock.unlock();
    if (!jobs.global_ui_state.running) return false;
    const job = jobs.global_ui_state.latestJob() orelse return false;
    if (id) |requested|
        if (!std.mem.eql(u8, requested, job.id())) return false;
    jobs.global_ui_state.stop_requested.store(true, .release);
    return true;
}

pub fn sampleValidity(valid: ?bool) []const u8 {
    return if (valid) |value| (if (value) "true" else "false") else "null";
}

pub fn soakVerdictJson(verdict: @FieldType(BenchmarkJob, "soak_verdict")) []const u8 {
    return switch (verdict orelse return "null") {
        .PASS => "\"PASS\"",
        .FAIL => "\"FAIL\"",
        .INCOMPLETE => "\"INCOMPLETE\"",
    };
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
