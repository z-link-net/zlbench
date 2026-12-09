//! 从 zlbench CLI 文本输出解析为结构化结果。
const std = @import("std");
const jobs = @import("jobs.zig");
const metrics_mod = @import("../stats/metrics.zig");

const c = @cImport({
    @cInclude("time.h");
});

/// 从 `zlbench run` CLI 文本输出中解析出的结构化结果。
pub const ParsedCliLog = struct {
    target_url: []const u8 = "",
    protocol: []const u8 = "",
    workers: usize = 0,
    concurrency: usize = 0,
    streams_per_conn: usize = 1,
    duration_s: f64 = 0.0,
    drain_duration_s: f64 = 0.0,
    requests_sent: u64 = 0,
    requests_completed: u64 = 0,
    requests_failed: u64 = 0,
    requests_aborted_at_stop: u64 = 0,
    requests_inflight: u64 = 0,
    status_2xx: u64 = 0,
    status_3xx: u64 = 0,
    status_4xx: u64 = 0,
    status_5xx: u64 = 0,
    status_other: u64 = 0,
    drained_completed: u64 = 0,
    drained_failed: u64 = 0,
    drained_non_2xx: u64 = 0,
    sample_valid: bool = true,
    validity_reason: []const u8 = "valid",
    qps: f64 = 0.0,
    throughput_mb_s: f64 = 0.0,
    throughput_bidi_mb_s: f64 = 0.0,
    handshake_avg_ms: f64 = 0.0,
    handshake_count: u64 = 0,
    errors_connect: u64 = 0,
    errors_timeout: u64 = 0,
    errors_read_write: u64 = 0,
    min_ms: f64 = 0.0,
    avg_ms: f64 = 0.0,
    p50_ms: f64 = 0.0,
    p75_ms: f64 = 0.0,
    p90_ms: f64 = 0.0,
    p99_ms: f64 = 0.0,
    p999_ms: f64 = 0.0,
    max_ms: f64 = 0.0,
    has_summary: bool = false,
};

fn trimWs(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn afterColon(line: []const u8) ?[]const u8 {
    const idx = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    return trimWs(line[idx + 1 ..]);
}

fn parseFirstU64(s: []const u8) ?u64 {
    const t = trimWs(s);
    var end: usize = 0;
    while (end < t.len and std.ascii.isDigit(t[end])) : (end += 1) {}
    if (end == 0) return null;
    return std.fmt.parseInt(u64, t[0..end], 10) catch null;
}

fn parseFirstF64(s: []const u8) ?f64 {
    const t = trimWs(s);
    var end: usize = 0;
    var seen_dot = false;
    while (end < t.len) : (end += 1) {
        const ch = t[end];
        if (std.ascii.isDigit(ch)) continue;
        if (ch == '.' and !seen_dot) {
            seen_dot = true;
            continue;
        }
        break;
    }
    if (end == 0) return null;
    return std.fmt.parseFloat(f64, t[0..end]) catch null;
}

fn extractKeyU64(s: []const u8, key: []const u8) ?u64 {
    const idx = std.mem.indexOf(u8, s, key) orelse return null;
    return parseFirstU64(s[idx + key.len ..]);
}

fn extractKeyF64(s: []const u8, key: []const u8) ?f64 {
    const idx = std.mem.indexOf(u8, s, key) orelse return null;
    return parseFirstF64(s[idx + key.len ..]);
}

fn parseLatencyLine(parsed: *ParsedCliLog, line: []const u8) void {
    const val = afterColon(line) orelse return;
    const ms = parseFirstF64(val) orelse return;
    if (std.mem.startsWith(u8, line, "Min:")) {
        parsed.min_ms = ms;
    } else if (std.mem.startsWith(u8, line, "Avg:")) {
        parsed.avg_ms = ms;
    } else if (std.mem.startsWith(u8, line, "P50:")) {
        parsed.p50_ms = ms;
    } else if (std.mem.startsWith(u8, line, "P75:")) {
        parsed.p75_ms = ms;
    } else if (std.mem.startsWith(u8, line, "P90:")) {
        parsed.p90_ms = ms;
    } else if (std.mem.startsWith(u8, line, "P99.9:")) {
        parsed.p999_ms = ms;
    } else if (std.mem.startsWith(u8, line, "P99:")) {
        parsed.p99_ms = ms;
    } else if (std.mem.startsWith(u8, line, "Max:")) {
        parsed.max_ms = ms;
    }
}

/// 解析 `zlbench run` 的标准输出文本（支持完整日志或仅 Summary 片段）。
pub fn parseCliOutput(text: []const u8) !ParsedCliLog {
    var parsed = ParsedCliLog{};
    var in_co_section = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = trimWs(raw_line);
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "Latency Distribution (CO Corrected")) {
            in_co_section = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "Latency Distribution:")) {
            in_co_section = false;
            continue;
        }
        if (std.mem.startsWith(u8, line, "Target:")) {
            if (afterColon(line)) |v| parsed.target_url = v;
        } else if (std.mem.startsWith(u8, line, "Protocol:")) {
            if (afterColon(line)) |v| parsed.protocol = v;
        } else if (std.mem.startsWith(u8, line, "Threads:")) {
            if (afterColon(line)) |v| {
                if (parseFirstU64(v)) |w| parsed.workers = @intCast(w);
            }
        } else if (std.mem.startsWith(u8, line, "Connections:")) {
            if (afterColon(line)) |v| {
                if (parseFirstU64(v)) |conns| parsed.concurrency = @intCast(conns);
                if (std.mem.indexOf(u8, v, "streams/conn")) |s_idx| {
                    var start = s_idx;
                    while (start > 0 and (v[start - 1] == ' ' or std.ascii.isDigit(v[start - 1]))) : (start -= 1) {}
                    if (parseFirstU64(v[start..s_idx])) |st| parsed.streams_per_conn = @intCast(@max(st, 1));
                }
            }
        } else if (std.mem.startsWith(u8, line, "Duration:")) {
            if (afterColon(line)) |v| {
                if (parseFirstF64(v)) |d| parsed.duration_s = d;
            }
        } else if (std.mem.startsWith(u8, line, "Drain:")) {
            if (afterColon(line)) |v| {
                if (std.mem.indexOf(u8, v, "completed=") != null) {
                    parsed.drained_completed = extractKeyU64(v, "completed=") orelse 0;
                    parsed.drained_failed = extractKeyU64(v, "failed=") orelse 0;
                    parsed.drained_non_2xx = extractKeyU64(v, "non_2xx=") orelse 0;
                } else if (parseFirstF64(v)) |d| {
                    parsed.drain_duration_s = d;
                }
            }
        } else if (std.mem.startsWith(u8, line, "Requests:")) {
            if (afterColon(line)) |v| {
                parsed.has_summary = true;
                if (parseFirstU64(v)) |tot| parsed.requests_sent = tot;
                if (std.mem.indexOfScalar(u8, v, ',')) |comma| {
                    if (parseFirstU64(v[comma + 1 ..])) |comp| parsed.requests_completed = comp;
                }
            }
        } else if (std.mem.startsWith(u8, line, "Terminal:")) {
            if (afterColon(line)) |v| {
                parsed.requests_failed = extractKeyU64(v, "failed=") orelse 0;
                parsed.requests_aborted_at_stop = extractKeyU64(v, "aborted_at_stop=") orelse 0;
                parsed.requests_inflight = extractKeyU64(v, "inflight=") orelse 0;
                parsed.status_2xx = extractKeyU64(v, "success_2xx=") orelse parsed.status_2xx;
            }
        } else if (std.mem.startsWith(u8, line, "Sample valid:")) {
            if (afterColon(line)) |v| {
                parsed.sample_valid = std.mem.startsWith(u8, v, "true");
                if (std.mem.indexOfScalar(u8, v, '(')) |lp| {
                    if (std.mem.indexOfScalarPos(u8, v, lp + 1, ')')) |rp| {
                        parsed.validity_reason = trimWs(v[lp + 1 .. rp]);
                    }
                }
            }
        } else if (std.mem.startsWith(u8, line, "Throughput:")) {
            if (afterColon(line)) |v| {
                parsed.has_summary = true;
                if (parseFirstF64(v)) |q| parsed.qps = q;
                parsed.throughput_mb_s = extractKeyF64(v, "recv ") orelse 0.0;
                parsed.throughput_bidi_mb_s = extractKeyF64(v, "bidi ") orelse 0.0;
            }
        } else if (std.mem.startsWith(u8, line, "Handshake Avg:")) {
            if (afterColon(line)) |v| {
                parsed.handshake_avg_ms = parseFirstF64(v) orelse 0.0;
                if (std.mem.indexOfScalar(u8, v, '(')) |lp| {
                    parsed.handshake_count = parseFirstU64(v[lp + 1 ..]) orelse 0;
                }
            }
        } else if (std.mem.startsWith(u8, line, "Status Codes:")) {
            if (afterColon(line)) |v| {
                parsed.status_2xx = extractKeyU64(v, "2xx=") orelse parsed.status_2xx;
                parsed.status_3xx = extractKeyU64(v, "3xx=") orelse 0;
                parsed.status_4xx = extractKeyU64(v, "4xx=") orelse 0;
                parsed.status_5xx = extractKeyU64(v, "5xx=") orelse 0;
                parsed.status_other = extractKeyU64(v, "other=") orelse 0;
            }
        } else if (std.mem.startsWith(u8, line, "Errors:")) {
            if (afterColon(line)) |v| {
                parsed.errors_connect = extractKeyU64(v, "connect=") orelse 0;
                parsed.errors_timeout = extractKeyU64(v, "timeout=") orelse 0;
                parsed.errors_read_write = extractKeyU64(v, "read/write=") orelse 0;
            }
        } else if (!in_co_section) {
            parseLatencyLine(&parsed, line);
        }
    }
    if (!parsed.has_summary) return error.UnrecognizedCliLog;
    if (parsed.requests_sent == 0 and parsed.requests_completed > 0) {
        parsed.requests_sent = parsed.requests_completed;
    }
    if (parsed.status_2xx == 0 and parsed.requests_completed > 0 and parsed.status_3xx == 0 and parsed.status_4xx == 0 and parsed.status_5xx == 0 and parsed.status_other == 0) {
        parsed.status_2xx = parsed.requests_completed;
    }
    return parsed;
}

fn recordWeightedSamples(hist: *metrics_mod.LatencyHistogram, ms: f64, count: usize) void {
    if (ms <= 0.0) return;
    const ns: u64 = @intFromFloat(@min(ms * 1_000_000.0, @as(f64, @floatFromInt(std.math.maxInt(u64) / 2))));
    for (0..count) |_| hist.record(ns);
}

fn buildAggregatedMetrics(p: ParsedCliLog) metrics_mod.AggregatedMetrics {
    var agg = metrics_mod.AggregatedMetrics{
        .total_workers = p.workers,
        .concurrency = p.concurrency,
        .streams_per_conn = p.streams_per_conn,
        .duration_s = p.duration_s,
        .drain_duration_s = p.drain_duration_s,
        .requests_sent = p.requests_sent,
        .requests_completed = p.requests_completed,
        .requests_failed = p.requests_failed,
        .requests_aborted_at_stop = p.requests_aborted_at_stop,
        .requests_inflight = p.requests_inflight,
        .requests_drained_completed = p.drained_completed,
        .requests_drained_failed = p.drained_failed,
        .requests_drained_non_2xx = p.drained_non_2xx,
        .valid = p.sample_valid,
        .validity_reason = p.validity_reason,
        .status_2xx = p.status_2xx,
        .status_3xx = p.status_3xx,
        .status_4xx = p.status_4xx,
        .status_5xx = p.status_5xx,
        .status_other = p.status_other,
        .errors_connect = p.errors_connect,
        .errors_timeout = p.errors_timeout,
        .errors_read_write = p.errors_read_write,
        .handshake_count = p.handshake_count,
        .handshake_avg_ms = p.handshake_avg_ms,
        .qps = p.qps,
        .throughput_mb_s = p.throughput_mb_s,
        .throughput_bidi_mb_s = p.throughput_bidi_mb_s,
    };
    recordWeightedSamples(&agg.latency, p.min_ms, 1);
    recordWeightedSamples(&agg.latency, p.p50_ms, 49);
    recordWeightedSamples(&agg.latency, p.p75_ms, 25);
    recordWeightedSamples(&agg.latency, p.p90_ms, 15);
    recordWeightedSamples(&agg.latency, p.p99_ms, 9);
    recordWeightedSamples(&agg.latency, if (p.max_ms > 0) p.max_ms else p.p999_ms, 1);
    if (p.min_ms > 0) agg.latency.min_ns = @intFromFloat(p.min_ms * 1_000_000.0);
    if (p.max_ms > 0) agg.latency.max_ns = @intFromFloat(p.max_ms * 1_000_000.0);
    return agg;
}

/// 解析 CLI 日志导入请求（支持 JSON 包装 `{ "log": "...", "project": "...", "target_url": "...", "protocol": "..." }` 或纯文本日志），
/// 创建任务槽位并持久化到 `zlbench_jobs.jsonl`。
pub fn importCliJob(allocator: std.mem.Allocator, body: []const u8) !jobs.BenchmarkJob {
    var log_text = trimWs(body);
    var project_override: []const u8 = "cli-import";
    var target_override: []const u8 = "";
    var proto_override: []const u8 = "";

    var parsed_json: ?std.json.Parsed(std.json.Value) = null;
    defer if (parsed_json) |*pj| pj.deinit();

    if (std.mem.startsWith(u8, log_text, "{")) {
        parsed_json = std.json.parseFromSlice(std.json.Value, allocator, log_text, .{}) catch return error.InvalidImportPayload;
        if (parsed_json.?.value != .object) return error.InvalidImportPayload;
        const obj = parsed_json.?.value.object;
        if (obj.get("log")) |v| {
            if (v == .string) log_text = trimWs(v.string) else return error.InvalidImportPayload;
        } else {
            return error.InvalidImportPayload;
        }
        if (obj.get("project")) |v| {
            if (v == .string and trimWs(v.string).len > 0) project_override = trimWs(v.string);
        }
        if (obj.get("target_url")) |v| {
            if (v == .string and trimWs(v.string).len > 0) target_override = trimWs(v.string);
        }
        if (obj.get("protocol")) |v| {
            if (v == .string and trimWs(v.string).len > 0) proto_override = trimWs(v.string);
        }
    }

    if (log_text.len == 0) return error.EmptyCliLog;
    const cli_parsed = try parseCliOutput(log_text);

    const final_target = if (target_override.len > 0)
        target_override
    else if (cli_parsed.target_url.len > 0)
        cli_parsed.target_url
    else
        "https://cli-import/";

    const final_proto = if (proto_override.len > 0)
        proto_override
    else if (cli_parsed.protocol.len > 0)
        cli_parsed.protocol
    else
        "h3";

    const agg = buildAggregatedMetrics(cli_parsed);
    const non_success = agg.requests_completed -| agg.status_2xx;
    const total_errors = non_success + agg.requests_failed + agg.requests_aborted_at_stop +
        agg.requests_drained_failed + agg.requests_drained_non_2xx;
    const error_rate_pct: f64 = if (agg.requests_sent > 0)
        @as(f64, @floatFromInt(total_errors)) * 100.0 / @as(f64, @floatFromInt(agg.requests_sent))
    else
        0.0;

    jobs.global_ui_state.lock.lock();
    defer jobs.global_ui_state.lock.unlock();

    const alloc_res = jobs.global_ui_state.allocateJobSlot();
    const job = alloc_res.job;
    job.* = .{};
    job.job_id_len = (std.fmt.bufPrint(&job.job_id_buf, "job-{d}", .{alloc_res.job_num}) catch return error.BufferTooSmall).len;
    if (!jobs.putFixedField(&job.project_buf, &job.project_len, project_override)) return error.FieldTooLong;
    if (!jobs.putFixedField(&job.target_url_buf, &job.target_url_len, final_target)) return error.FieldTooLong;
    if (!jobs.putFixedField(&job.scenario_buf, &job.scenario_len, "cli-import")) return error.FieldTooLong;
    if (!jobs.putFixedField(&job.protocol_buf, &job.protocol_len, final_proto)) return error.FieldTooLong;
    _ = jobs.putFixedField(&job.reason_buf, &job.reason_len, cli_parsed.validity_reason);

    job.concurrency = cli_parsed.concurrency;
    job.duration_s = cli_parsed.duration_s;
    job.elapsed_s = cli_parsed.duration_s;
    job.created_at_s = @intCast(c.time(null));
    job.status = .COMPLETED;
    job.sample_valid = cli_parsed.sample_valid;
    job.qps = cli_parsed.qps;
    job.mb_s = cli_parsed.throughput_mb_s;
    job.p50_ms = cli_parsed.p50_ms;
    job.p90_ms = cli_parsed.p90_ms;
    job.p99_ms = cli_parsed.p99_ms;
    job.errors = total_errors;
    job.total_requests = agg.requests_sent;
    job.error_rate_pct = error_rate_pct;
    job.sla_pass = cli_parsed.sample_valid and agg.requests_completed > 0 and error_rate_pct <= job.max_error_rate;
    job.last_agg = agg;

    jobs.persistJobLocked(job);
    return job.*;
}

test "cli_import: parses full zlbench CLI summary output" {
    const sample =
        \\Target:         https://192.168.2.148:9443/
        \\Protocol:       h3
        \\Threads:        8 workers
        \\Connections:    1000 conns, 1 streams/conn (Total target in-flight: 1000)
        \\Duration:       5.00 s
        \\Drain:          0.032 s
        \\Requests:       246174 total, 246174 completed
        \\Terminal:       failed=0, aborted_at_stop=0, inflight=0, success_2xx=246174
        \\Drain:          completed=983, failed=0, non_2xx=0 (excluded from measurement rates/latency)
        \\Sample valid:   true (valid)
        \\Throughput:     49234.80 req/sec (recv 4.28 MB/s, bidi 9.81 MB/s)
        \\Handshake Avg:  0.00 ms (0 handshakes)
        \\Status Codes:   2xx=246174, 3xx=0, 4xx=0, 5xx=0, other=0
        \\Errors:         connect=0, timeout=0, read/write=0
        \\Latency Distribution:
        \\  Min:          0.623 ms
        \\  Avg:          19.916 ms
        \\  P50:          16.330 ms
        \\  P75:          23.567 ms
        \\  P90:          32.890 ms
        \\  P99:          63.677 ms
        \\  P99.9:        295.632 ms
        \\  Max:          633.471 ms
    ;
    const p = try parseCliOutput(sample);
    try std.testing.expectEqualStrings("https://192.168.2.148:9443/", p.target_url);
    try std.testing.expectEqualStrings("h3", p.protocol);
    try std.testing.expectEqual(@as(usize, 8), p.workers);
    try std.testing.expectEqual(@as(usize, 1000), p.concurrency);
    try std.testing.expectEqual(@as(u64, 246174), p.requests_completed);
    try std.testing.expect(p.sample_valid);
    try std.testing.expectApproxEqAbs(@as(f64, 49234.80), p.qps, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 63.677), p.p99_ms, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 633.471), p.max_ms, 0.001);
}

test "cli_import: rejects unrecognized text without summary" {
    try std.testing.expectError(error.UnrecognizedCliLog, parseCliOutput("hello world\nno metrics here\n"));
}
