//! CSV 与 JUnit XML 报告格式导出。
//!
//! P2-11: 补充 CI/CD 管道友好的报告格式——CSV 用于电子表格/数据分析，
//! JUnit XML 用于 Jenkins/GitLab CI 的测试结果集成。
//!
//! 正确性要点：target_url / host / cpu_model 等自由文本可能含逗号、引号、
//! `&`、`<` 等字符。CSV 若不按 RFC4180 引号包裹会错列；JUnit 若不转义 XML
//! 实体（裸 `&` 极常见于 query string）会直接让 Jenkins/GitLab 解析失败。
//! 因此所有自由文本字段必须先经 csvCell / xmlEsc 转义再落盘。

const std = @import("std");
pub const metrics = @import("../stats/metrics.zig");
pub const report = @import("report.zig");

/// RFC4180 CSV 字段转义：含逗号/双引号/CR/LF 时用双引号包裹并把内部 " 翻倍。
/// 返回写入 buf 后的切片；buf 不足时返回错误（fail-closed，绝不产出错行列）。
fn csvCell(buf: []u8, s: []const u8) ![]const u8 {
    var need_quote = false;
    for (s) |ch| {
        if (ch == ',' or ch == '"' or ch == '\n' or ch == '\r') {
            need_quote = true;
            break;
        }
    }
    if (!need_quote) {
        if (s.len > buf.len) return error.FieldTooLong;
        @memcpy(buf[0..s.len], s);
        return buf[0..s.len];
    }
    if (buf.len < 2) return error.FieldTooLong;
    var i: usize = 0;
    buf[i] = '"';
    i += 1;
    for (s) |ch| {
        const reserve: usize = if (ch == '"') 2 else 1;
        if (i + reserve > buf.len - 1) return error.FieldTooLong; // 预留收尾引号
        if (ch == '"') {
            buf[i] = '"';
            buf[i + 1] = '"';
            i += 2;
        } else {
            buf[i] = ch;
            i += 1;
        }
    }
    if (i + 1 > buf.len) return error.FieldTooLong;
    buf[i] = '"';
    i += 1;
    return buf[0..i];
}

/// XML 实体转义（属性值与文本节点通用）：& < > " ' 全部转。
/// 属性/文本两种上下文都安全；buf 不足返回错误（fail-closed，绝不产出非法 XML）。
fn xmlEsc(buf: []u8, s: []const u8) ![]const u8 {
    var i: usize = 0;
    for (s) |ch| {
        var piece: ?[]const u8 = null;
        switch (ch) {
            '&' => piece = "&amp;",
            '<' => piece = "&lt;",
            '>' => piece = "&gt;",
            '"' => piece = "&quot;",
            '\'' => piece = "&apos;",
            else => {},
        }
        if (piece) |e| {
            if (i + e.len > buf.len) return error.FieldTooLong;
            @memcpy(buf[i..][0..e.len], e);
            i += e.len;
        } else {
            if (i + 1 > buf.len) return error.FieldTooLong;
            buf[i] = ch;
            i += 1;
        }
    }
    return buf[0..i];
}

/// 导出单次 run 结果为 CSV 格式
pub fn writeRunCsv(bw: *report.BufferWriter, meta: report.ReportMetadata, agg: *const metrics.AggregatedMetrics) !void {
    // CSV 表头
    try bw.print("timestamp,target_url,proto,duration_s,concurrency,workers,qps,throughput_mb_s,requests_sent,requests_completed,requests_failed,status_2xx,status_3xx,status_4xx,status_5xx,errors_connect,errors_timeout,errors_read_write,latency_p50_ms,latency_p90_ms,latency_p99_ms,latency_max_ms,sla_verdict,run_id,git_sha,sut_sha,host,kernel,cpu_model,cpu_count\n", .{});

    const p50_ms = @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0;
    const p90_ms = @as(f64, @floatFromInt(agg.latency.percentile(90.0))) / 1_000_000.0;
    const p99_ms = @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0;
    const max_ms = @as(f64, @floatFromInt(agg.latency.max_ns)) / 1_000_000.0;

    const env = meta.environment;
    var b_ts: [64]u8 = undefined;
    var b_url: [8192]u8 = undefined;
    var b_proto: [32]u8 = undefined;
    var b_sla: [64]u8 = undefined;
    var b_run: [128]u8 = undefined;
    var b_git: [128]u8 = undefined;
    var b_sut: [128]u8 = undefined;
    var b_host: [256]u8 = undefined;
    var b_kernel: [256]u8 = undefined;
    var b_cpu: [512]u8 = undefined;
    const c_ts = try csvCell(&b_ts, meta.timestamp);
    const c_url = try csvCell(&b_url, meta.target_url);
    const c_proto = try csvCell(&b_proto, meta.proto);
    const c_sla = try csvCell(&b_sla, meta.sla_verdict);
    var c_run: []const u8 = "";
    var c_git: []const u8 = "";
    var c_sut: []const u8 = "";
    var c_host: []const u8 = "";
    var c_kernel: []const u8 = "";
    var c_cpu: []const u8 = "";
    if (env) |e| {
        c_run = try csvCell(&b_run, e.run_id.slice());
        c_git = try csvCell(&b_git, e.git_sha.slice());
        c_sut = try csvCell(&b_sut, e.sut_sha.slice());
        c_host = try csvCell(&b_host, e.host.slice());
        c_kernel = try csvCell(&b_kernel, e.kernel.slice());
        c_cpu = try csvCell(&b_cpu, e.cpu_model.slice());
    }
    try bw.print("{s},{s},{s},{d:.1},{d},{d},{d:.2},{d:.2},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d:.3},{d:.3},{d:.3},{d:.3},{s},{s},{s},{s},{s},{s},{s},{d}\n", .{
        c_ts,
        c_url,
        c_proto,
        meta.duration_s,
        meta.concurrency,
        meta.workers,
        agg.qps,
        agg.throughput_mb_s,
        agg.requests_sent,
        agg.requests_completed,
        agg.requests_failed,
        agg.status_2xx,
        agg.status_3xx,
        agg.status_4xx,
        agg.status_5xx,
        agg.errors_connect,
        agg.errors_timeout,
        agg.errors_read_write,
        p50_ms,
        p90_ms,
        p99_ms,
        max_ms,
        c_sla,
        c_run,
        c_git,
        c_sut,
        c_host,
        c_kernel,
        c_cpu,
        if (env) |e| e.cpu_count else 0,
    });
}

/// 导出阶梯压测结果为 CSV 格式
pub fn writeLadderCsv(bw: *report.BufferWriter, meta: report.ReportMetadata, steps: []const report.LadderStepData) !void {
    try bw.print("step,target_url,proto,concurrency,qps,p50_ms,p90_ms,p99_ms,errors,error_rate_pct,sla_pass\n", .{});

    var b_url: [8192]u8 = undefined;
    var b_proto: [32]u8 = undefined;
    const c_url = try csvCell(&b_url, meta.target_url);
    const c_proto = try csvCell(&b_proto, meta.proto);

    for (steps, 0..) |s, i| {
        try bw.print("{d},{s},{s},{d},{d:.2},{d:.3},{d:.3},{d:.3},{d},{d:.4},{s}\n", .{
            i + 1,
            c_url,
            c_proto,
            s.concurrency,
            s.qps,
            s.p50_ms,
            s.p90_ms,
            s.p99_ms,
            s.errors,
            s.error_rate_pct,
            if (s.sla_pass) "PASS" else "FAIL",
        });
    }
}

/// 导出单次 run 结果为 JUnit XML 格式（CI 集成友好）
pub fn writeRunJunitXml(bw: *report.BufferWriter, meta: report.ReportMetadata, agg: *const metrics.AggregatedMetrics) !void {
    const p50_ms = @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0;
    const p99_ms = @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0;

    var x_url_b: [16384]u8 = undefined;
    var x_proto_b: [64]u8 = undefined;
    var x_sla_b: [128]u8 = undefined;
    var x_ts_b: [64]u8 = undefined;
    const x_url = try xmlEsc(&x_url_b, meta.target_url);
    const x_proto = try xmlEsc(&x_proto_b, meta.proto);
    const x_sla = try xmlEsc(&x_sla_b, meta.sla_verdict);
    const x_ts = try xmlEsc(&x_ts_b, meta.timestamp);

    try bw.print("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n", .{});
    try bw.print("<testsuite name=\"zlbench\" tests=\"{d}\" failures=\"{d}\" errors=\"0\" time=\"{d:.1}\" timestamp=\"{s}\">\n", .{
        @as(usize, 1), // 1 test case
        @as(usize, if (meta.sla_pass) 0 else 1), // failures
        meta.duration_s,
        x_ts,
    });

    // 性能基准测试用例
    try bw.print("  <testcase classname=\"zlbench.performance\" name=\"{s}_c{d}_{s}\" time=\"{d:.1}\">\n", .{
        x_proto,
        meta.concurrency,
        x_url,
        meta.duration_s,
    });

    // SLA 失败时输出 failure
    if (!meta.sla_pass) {
        try bw.print("    <failure message=\"SLA verdict: {s}\" type=\"PerformanceRegression\">\n", .{x_sla});
        try bw.print("      QPS: {d:.2} | P50: {d:.3}ms | P99: {d:.3}ms | Errors: {d}\n", .{
            agg.qps, p50_ms, p99_ms, agg.requests_failed,
        });
        try bw.print("    </failure>\n", .{});
    }

    // 系统输出（性能数据作为标准输出附在 testcase 内）
    try bw.print("    <system-out>\n", .{});
    try bw.print("      target_url: {s}\n", .{x_url});
    try bw.print("      protocol: {s}\n", .{x_proto});
    try bw.print("      duration_s: {d:.1}\n", .{meta.duration_s});
    try bw.print("      concurrency: {d}\n", .{meta.concurrency});
    try bw.print("      qps: {d:.2}\n", .{agg.qps});
    try bw.print("      throughput_mb_s: {d:.2}\n", .{agg.throughput_mb_s});
    try bw.print("      requests_sent: {d}\n", .{agg.requests_sent});
    try bw.print("      requests_completed: {d}\n", .{agg.requests_completed});
    try bw.print("      requests_failed: {d}\n", .{agg.requests_failed});
    try bw.print("      status_2xx: {d}\n", .{agg.status_2xx});
    try bw.print("      status_3xx: {d}\n", .{agg.status_3xx});
    try bw.print("      status_4xx: {d}\n", .{agg.status_4xx});
    try bw.print("      status_5xx: {d}\n", .{agg.status_5xx});
    try bw.print("      latency_p50_ms: {d:.3}\n", .{p50_ms});
    try bw.print("      latency_p99_ms: {d:.3}\n", .{p99_ms});
    try bw.print("      errors_connect: {d}\n", .{agg.errors_connect});
    try bw.print("      errors_timeout: {d}\n", .{agg.errors_timeout});
    try bw.print("      errors_read_write: {d}\n", .{agg.errors_read_write});
    try bw.print("      sla_verdict: {s}\n", .{x_sla});
    try bw.print("    </system-out>\n", .{});

    try bw.print("  </testcase>\n", .{});
    try bw.print("</testsuite>\n", .{});
}

/// 导出阶梯压测结果为 JUnit XML 格式
pub fn writeLadderJunitXml(bw: *report.BufferWriter, meta: report.ReportMetadata, steps: []const report.LadderStepData) !void {
    var failures: usize = 0;
    for (steps) |s| if (!s.sla_pass) {
        failures += 1;
    };

    var x_ts_b: [64]u8 = undefined;
    const x_ts = try xmlEsc(&x_ts_b, meta.timestamp);

    try bw.print("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n", .{});
    try bw.print("<testsuite name=\"zlbench-ladder\" tests=\"{d}\" failures=\"{d}\" errors=\"0\" time=\"{d:.1}\" timestamp=\"{s}\">\n", .{
        steps.len,
        failures,
        meta.duration_s,
        x_ts,
    });

    for (steps, 0..) |s, i| {
        try bw.print("  <testcase classname=\"zlbench.ladder\" name=\"step{d}_c{d}\" time=\"{d:.1}\">\n", .{
            i + 1,
            s.concurrency,
            meta.duration_s / @as(f64, @floatFromInt(steps.len)),
        });

        if (!s.sla_pass) {
            try bw.print("    <failure message=\"SLA failed at concurrency {d}\" type=\"PerformanceRegression\">\n", .{s.concurrency});
            try bw.print("      QPS: {d:.2} | P99: {d:.3}ms | Errors: {d} | ErrorRate: {d:.4}%\n", .{
                s.qps, s.p99_ms, s.errors, s.error_rate_pct,
            });
            try bw.print("    </failure>\n", .{});
        }

        try bw.print("    <system-out>\n", .{});
        try bw.print("      concurrency: {d}\n", .{s.concurrency});
        try bw.print("      qps: {d:.2}\n", .{s.qps});
        try bw.print("      p50_ms: {d:.3}\n", .{s.p50_ms});
        try bw.print("      p90_ms: {d:.3}\n", .{s.p90_ms});
        try bw.print("      p99_ms: {d:.3}\n", .{s.p99_ms});
        try bw.print("      errors: {d}\n", .{s.errors});
        try bw.print("      error_rate_pct: {d:.4}\n", .{s.error_rate_pct});
        try bw.print("    </system-out>\n", .{});
        try bw.print("  </testcase>\n", .{});
    }

    try bw.print("</testsuite>\n", .{});
}

test "csv: csvCell passes plain text, quotes special chars, fails closed on overflow" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("abc", try csvCell(&buf, "abc"));
    try std.testing.expectEqualStrings("\"a,b\"", try csvCell(&buf, "a,b"));
    try std.testing.expectEqualStrings("\"x\"\"y\"", try csvCell(&buf, "x\"y"));
    // 恰好容纳 "a," → "\"a,\"" 共 4 字节
    var exact4: [4]u8 = undefined;
    try std.testing.expectEqualStrings("\"a,\"", try csvCell(&exact4, "a,"));
    // 无引号需求但超容 → fail closed
    var tiny: [4]u8 = undefined;
    try std.testing.expectError(error.FieldTooLong, csvCell(&tiny, "toolong"));
    // 需引号且翻倍后放不下 → fail closed
    var tight: [3]u8 = undefined;
    try std.testing.expectError(error.FieldTooLong, csvCell(&tight, "a,\"b,c"));
}

test "csv: xmlEsc escapes ampersand/angle/quote and fails closed on overflow" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("a&amp;b", try xmlEsc(&buf, "a&b"));
    try std.testing.expectEqualStrings("&lt;x&gt;", try xmlEsc(&buf, "<x>"));
    try std.testing.expectEqualStrings("q&quot;r", try xmlEsc(&buf, "q\"r"));
    try std.testing.expectEqualStrings("plain", try xmlEsc(&buf, "plain"));
    var tiny: [3]u8 = undefined;
    try std.testing.expectError(error.FieldTooLong, xmlEsc(&tiny, "a&b")); // & → 5 字节
}

test "csv: writeRunCsv quotes a URL containing comma and double quote" {
    var bw = report.BufferWriter{ .allocator = std.testing.allocator };
    defer bw.deinit();
    const meta = report.ReportMetadata{ .target_url = "http://h/p?a=1,2&x=\"q\"", .proto = "h1" };
    var agg = metrics.AggregatedMetrics{};
    agg.requests_sent = 1;
    agg.requests_completed = 1;
    agg.status_2xx = 1;
    try writeRunCsv(&bw, meta, &agg);
    const out = bw.list.items;
    // 含逗号/引号的 URL 必须整体加引号且内部 " 翻倍，绝不错列
    try std.testing.expect(std.mem.indexOf(u8, out, "\"http://h/p?a=1,2&x=\"\"q\"\"\"") != null);
    // 守恒判定：数据行的"顶层逗号数"必须等于表头（引号内逗号不计），否则列错位
    const nl = std.mem.indexOfScalar(u8, out, '\n').?;
    const header = out[0..nl];
    const data = out[nl + 1 ..];
    const Counter = struct {
        fn count(line: []const u8) usize {
            var c: usize = 0;
            var q = false;
            for (line) |ch| {
                if (ch == '"') q = !q else if (ch == ',' and !q) c += 1;
            }
            return c;
        }
    };
    try std.testing.expectEqual(Counter.count(header), Counter.count(data));
}

test "csv: writeRunJunitXml escapes & and <> so the XML stays well-formed" {
    var bw = report.BufferWriter{ .allocator = std.testing.allocator };
    defer bw.deinit();
    const meta = report.ReportMetadata{ .target_url = "http://h/a?x=1&y=<2>", .proto = "h1" };
    var agg = metrics.AggregatedMetrics{};
    agg.requests_sent = 1;
    agg.requests_completed = 1;
    agg.status_2xx = 1;
    try writeRunJunitXml(&bw, meta, &agg);
    const out = bw.list.items;
    try std.testing.expect(std.mem.indexOf(u8, out, "x=1&amp;y=&lt;2&gt;") != null);
    // 不得出现裸 & （未构成实体的 &y=）
    try std.testing.expect(std.mem.indexOf(u8, out, "&y=") == null);
    // 不得出现破坏标签结构的裸 < （URL 里的 < 必须已转义）
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        if (out[i] == '<' and i + 1 < out.len) {
            const nx = out[i + 1];
            // 合法的起始只可能是 '/' 或已知标签首字母；此处确保 URL 的 '<' 未泄漏成 '<2'
            try std.testing.expect(!(nx >= '0' and nx <= '9'));
        }
    }
}
