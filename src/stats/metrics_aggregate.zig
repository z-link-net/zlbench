//! 指标聚合：跨 worker/生成器合并与报告明细释放。
const std = @import("std");
const environ_mod = @import("environ.zig");
const swallowed = @import("../swallowed.zig");
const metrics_types = @import("metrics_types.zig");
const metrics_worker = @import("metrics_worker.zig");
const stdout = @import("stdout.zig");

const LatencyHistogram = metrics_types.LatencyHistogram;
const GeneratorMetrics = metrics_worker.GeneratorMetrics;
const WorkerMetrics = metrics_worker.WorkerMetrics;
const writeStdout = stdout.writeStdout;

const OfferedLoad = struct {
    target_qps: ?u64,
    sent_qps: ?f64,
    shortfall_qps: ?f64,
};

fn offeredLoad(target_qps: u64, sent: u64, duration_s: f64) OfferedLoad {
    const has_window = std.math.isFinite(duration_s) and duration_s > 0;
    const sent_qps: ?f64 = if (has_window) @as(f64, @floatFromInt(sent)) / duration_s else null;
    return .{
        .target_qps = if (target_qps > 0) target_qps else null,
        .sent_qps = sent_qps,
        .shortfall_qps = if (target_qps > 0 and sent_qps != null)
            @max(0, @as(f64, @floatFromInt(target_qps)) - sent_qps.?)
        else
            null,
    };
}

/// 分布式单个 endpoint/节点的明细快照（供 --json 的 "nodes" 数组与报表消费）。
///
/// 内存所有权：host/bind_ip 借用 ZlbenchConfig 内部字符串（其生命周期覆盖到
/// main.zig 打印完成，runDistributed 只拷贝这些切片、不拥有它们）；error_msg
/// 和 worker_cpu_ids 由 AggregatedMetrics.freeReportDetails 释放。
/// 单机路径与非采集路径下整份数组不存在（per_node == null），不产生任何堆占用。
pub const PerNodeMetric = struct {
    generator: ?GeneratorMetrics = null,
    worker_cpu_ids: ?[]?u16 = null,
    host: []const u8,
    bind_ip: []const u8,
    conns: usize,
    success: bool,
    qps: f64,
    p99_ms: f64,
    duration_s: f64 = 0.0,
    target_rate_qps: u64 = 0,
    drain_duration_s: f64 = 0.0,
    requests_sent: u64,
    requests_completed: u64,
    requests_failed: u64,
    requests_aborted_at_stop: u64,
    requests_drained_completed: u64 = 0,
    requests_drained_failed: u64 = 0,
    requests_drained_non_2xx: u64 = 0,
    status_2xx: u64,
    errors_connect: u64,
    errors_timeout: u64,
    errors_read_write: u64,
    client_samples: u64 = 0,
    client_softnet_drops: ?u64 = null,
    client_cpu_pct_peak: f64 = 0.0,
    client_saturation: []const u8 = "none",
    error_msg: ?[]const u8,
};

/// 把 s 写成 JSON 字符串字面量（含引号与转义）放进 buf，返回其切片；溢出返回 null。
/// fail-closed：宁可让调用方判定"放不下"而放弃整份输出，也不吐半截非法 JSON。
pub fn quoteJsonField(buf: []u8, s: []const u8) ?[]const u8 {
    if (buf.len < 2) return null;
    var i: usize = 1;
    buf[0] = '"';
    for (s) |ch| {
        var tmp = [1]u8{ch};
        var piece: []const u8 = undefined;
        switch (ch) {
            '"' => piece = "\\\"",
            '\\' => piece = "\\\\",
            '\n' => piece = "\\n",
            '\r' => piece = "\\r",
            '\t' => piece = "\\t",
            else => {
                if (ch < 0x20) {
                    if (i + 6 > buf.len - 1) return null; // \u00xx 固定 6 字节，预留收尾引号
                    const r = std.fmt.bufPrint(buf[i..], "\\u{x:0>4}", .{ch}) catch return null;
                    i += r.len;
                    continue;
                }
                piece = tmp[0..];
            },
        }
        if (i + piece.len > buf.len - 1) return null;
        @memcpy(buf[i..][0..piece.len], piece);
        i += piece.len;
    }
    if (i + 1 > buf.len) return null;
    buf[i] = '"';
    return buf[0 .. i + 1];
}

/// 聚合所有 Worker 线程后的全局统计报表
pub const AggregatedMetrics = struct {
    generator: GeneratorMetrics = .{},
    worker_cpu_ids: ?[]?u16 = null,
    measurement_start_unix_ns: ?u64 = null,
    measurement_end_unix_ns: ?u64 = null,
    total_workers: usize = 0,
    concurrency: usize = 0,
    streams_per_conn: usize = 1,
    duration_s: f64 = 0.0,
    drain_duration_s: f64 = 0.0,

    requests_sent: u64 = 0,
    requests_completed: u64 = 0,
    requests_failed: u64 = 0,
    requests_aborted_at_stop: u64 = 0,
    requests_inflight: u64 = 0,
    requests_drained_completed: u64 = 0,
    requests_drained_failed: u64 = 0,
    requests_drained_non_2xx: u64 = 0,
    valid: bool = false,
    validity_reason: []const u8 = "not_evaluated",
    /// true = 被 SIGINT/SIGTERM 提前中止，本报表为部分数据（口径见 README）
    aborted: bool = false,
    status_2xx: u64 = 0,
    status_3xx: u64 = 0,
    status_4xx: u64 = 0,
    status_5xx: u64 = 0,
    status_other: u64 = 0,

    errors_connect: u64 = 0,
    errors_timeout: u64 = 0,
    errors_read_write: u64 = 0,

    bytes_received: u64 = 0,
    bytes_sent: u64 = 0,

    handshake_count: u64 = 0,
    handshake_avg_ms: f64 = 0.0,

    qps: f64 = 0.0,
    target_rate_qps: u64 = 0,
    /// 仅下行（bytes_received）吞吐，保留旧口径兼容既有报表与门禁脚本。
    throughput_mb_s: f64 = 0.0,
    /// 双向吞吐（bytes_sent + bytes_received）。上传型负载只看下行会严重低估带宽。
    throughput_bidi_mb_s: f64 = 0.0,

    // ── 客户端饱和指标（P2-3）────────────────────────────────────────────
    // 由调用方在压测结束后从 saturation.Monitor 填入。命名带 client_ 前缀，
    // 避免和被测系统的 CPU/内存混在一起看。
    /// 采样区间数（0 = 本次运行没有区间采样，下面的字段都不可用）
    client_samples: u64 = 0,
    /// none / warning / critical
    client_saturation: []const u8 = "none",
    client_cpu_pct_peak: f64 = 0.0,
    client_softnet_drops: u64 = 0,
    client_retrans_segs: u64 = 0,
    client_rss_kb_peak: u64 = 0,
    client_fds_peak: u64 = 0,

    /// 分布式各 endpoint 明细；仅 runDistributed(collect_per_node=true) 时填充，
    /// 其余路径（单机、ladder/soak/adaptive/capacity 的子聚合）恒为 null，不持有堆。
    per_node: ?[]PerNodeMetric = null,

    latency: LatencyHistogram = .{},
    latency_co: LatencyHistogram = .{},
    failure_latency: LatencyHistogram = .{},

    pub fn aggregate(workers: []const WorkerMetrics, duration_s: f64, concurrency: usize, streams: usize, tolerate_errors: bool) AggregatedMetrics {
        var agg = AggregatedMetrics{
            .total_workers = workers.len,
            .concurrency = concurrency,
            .streams_per_conn = streams,
            .duration_s = duration_s,
        };

        var hs_sum: u128 = 0;
        for (workers) |*w| {
            agg.generator.merge(w.generator);
            agg.requests_sent += w.requests_sent;
            agg.requests_completed += w.requests_completed;
            agg.requests_failed += w.requests_failed;
            agg.requests_aborted_at_stop += w.requests_aborted_at_stop;
            agg.requests_drained_completed += w.requests_drained_completed;
            agg.requests_drained_failed += w.requests_drained_failed;
            agg.requests_drained_non_2xx += w.requests_drained_non_2xx;
            agg.status_2xx += w.status_2xx;
            agg.status_3xx += w.status_3xx;
            agg.status_4xx += w.status_4xx;
            agg.status_5xx += w.status_5xx;
            agg.status_other += w.status_other;

            agg.errors_connect += w.errors_connect -| w.warmup_errors_connect;
            agg.errors_timeout += w.errors_timeout -| w.warmup_errors_timeout;
            agg.errors_read_write += w.errors_read_write -| w.warmup_errors_read_write;

            agg.bytes_received += w.bytes_received -| w.warmup_bytes_received;
            agg.bytes_sent += w.bytes_sent -| w.warmup_bytes_sent;

            agg.handshake_count += w.handshake_count -| w.warmup_handshake_count;
            hs_sum += w.handshake_time_ns_sum -| w.warmup_handshake_time_ns_sum;

            agg.latency.merge(&w.latency);
            agg.latency_co.merge(&w.latency_co);
            agg.failure_latency.merge(&w.failure_latency);
        }

        agg.finalize(tolerate_errors);

        if (agg.handshake_count > 0) {
            agg.handshake_avg_ms = (@as(f64, @floatFromInt(hs_sum)) / @as(f64, @floatFromInt(agg.handshake_count))) / 1_000_000.0;
        }

        return agg;
    }

    /// 聚合/合并完成后重算守恒式、有效性与派生速率。
    /// 分布式编排合并各节点计数后必须调用本函数，禁止直接写死 `valid = true`。
    pub fn finalize(self: *AggregatedMetrics, tolerate_errors: bool) void {
        const terminal = self.requests_completed + self.requests_failed + self.requests_drained_completed + self.requests_drained_failed + self.requests_aborted_at_stop;
        self.requests_inflight = if (self.requests_sent >= terminal) self.requests_sent - terminal else 0;
        const status_total = self.status_2xx + self.status_3xx + self.status_4xx + self.status_5xx + self.status_other;
        self.validity_reason = self.computeValidityReason(status_total, terminal, tolerate_errors);
        self.valid = std.mem.eql(u8, self.validity_reason, "valid");

        if (self.duration_s > 0.0) {
            const d = self.duration_s;
            self.qps = @as(f64, @floatFromInt(self.requests_completed)) / d;
            self.throughput_mb_s = (@as(f64, @floatFromInt(self.bytes_received)) / (1024.0 * 1024.0)) / d;
            self.throughput_bidi_mb_s = (@as(f64, @floatFromInt(self.bytes_received + self.bytes_sent)) / (1024.0 * 1024.0)) / d;
        }
    }

    /// 释放选配的绑核明细和节点报表；节点 host/bind_ip 借用配置。
    pub fn freeReportDetails(self: *AggregatedMetrics, allocator: std.mem.Allocator) void {
        if (self.worker_cpu_ids) |ids| allocator.free(ids);
        self.worker_cpu_ids = null;
        const nodes = self.per_node orelse return;
        for (nodes) |*n| {
            if (n.error_msg) |m| allocator.free(m);
            if (n.worker_cpu_ids) |ids| allocator.free(ids);
        }
        allocator.free(nodes);
        self.per_node = null;
    }

    fn computeValidityReason(self: *const AggregatedMetrics, status_total: u64, terminal: u64, tolerate_errors: bool) []const u8 {
        if (!std.math.isFinite(self.duration_s) or self.duration_s <= 0.0) return "invalid_measurement_window";
        if (self.requests_sent == 0) return "zero_requests_sent";
        if (self.requests_inflight != 0 or self.requests_sent != terminal) return "request_count_not_conserved";
        if (status_total != self.requests_completed) return "response_status_count_mismatch";
        if (self.latency.count != self.requests_completed or self.failure_latency.count != self.requests_failed) return "latency_sample_count_mismatch";
        if (self.requests_aborted_at_stop != 0) return "drain_incomplete";
        if (tolerate_errors) return "valid";
        // 严格门禁（默认 fail-closed）：
        if (self.requests_drained_non_2xx != 0) return "non_2xx_response";
        if (self.requests_completed == 0 or self.status_2xx == 0) return "no_successful_2xx_response";
        if (self.requests_failed != 0 or self.requests_drained_failed != 0 or self.errors_connect != 0 or self.errors_timeout != 0 or self.errors_read_write != 0) return "request_or_transport_errors";
        if (self.requests_drained_non_2xx != 0 or self.status_3xx != 0 or self.status_4xx != 0 or self.status_5xx != 0 or self.status_other != 0) return "non_2xx_response";
        return "valid";
    }

    /// 终端高保真格式化输出
    pub fn printSummary(self: *const AggregatedMetrics, show_latency: bool) void {
        std.debug.print("\n========================= zlbench Summary =========================\n", .{});
        std.debug.print("Threads:        {d} workers\n", .{self.total_workers});
        std.debug.print("Connections:    {d} conns, {d} streams/conn (Total target in-flight: {d})\n", .{
            self.concurrency,
            self.streams_per_conn,
            self.concurrency * self.streams_per_conn,
        });
        std.debug.print("Duration:       {d:.2} s\n", .{self.duration_s});
        std.debug.print("Drain:          {d:.3} s\n", .{self.drain_duration_s});
        std.debug.print("-------------------------------------------------------------------\n", .{});
        std.debug.print("Requests:       {d} total, {d} completed\n", .{ self.requests_sent, self.requests_completed });
        std.debug.print("Terminal:       failed={d}, aborted_at_stop={d}, inflight={d}, success_2xx={d}\n", .{
            self.requests_failed, self.requests_aborted_at_stop, self.requests_inflight, self.status_2xx,
        });
        std.debug.print("Drain:          completed={d}, failed={d}, non_2xx={d} (excluded from measurement rates/latency)\n", .{ self.requests_drained_completed, self.requests_drained_failed, self.requests_drained_non_2xx });
        std.debug.print("Sample valid:   {s} ({s})\n", .{ if (self.valid) "true" else "false", self.validity_reason });
        if (self.aborted) std.debug.print("!!! 报表为部分数据：运行被 SIGINT/SIGTERM 提前中止\n", .{});
        std.debug.print("Throughput:     {d:.2} req/sec (recv {d:.2} MB/s, bidi {d:.2} MB/s)\n", .{ self.qps, self.throughput_mb_s, self.throughput_bidi_mb_s });
        if (self.client_samples > 0) {
            std.debug.print("Client Side:    {s} (cpu peak {d:.0}%, softnet drops {d}, retrans {d}, rss {d} MB, fds {d})\n", .{
                self.client_saturation,
                self.client_cpu_pct_peak,
                self.client_softnet_drops,
                self.client_retrans_segs,
                self.client_rss_kb_peak / 1024,
                self.client_fds_peak,
            });
        }
        std.debug.print("Handshake Avg:  {d:.2} ms ({d} handshakes)\n", .{ self.handshake_avg_ms, self.handshake_count });
        std.debug.print("Status Codes:   2xx={d}, 3xx={d}, 4xx={d}, 5xx={d}, other={d}\n", .{
            self.status_2xx,
            self.status_3xx,
            self.status_4xx,
            self.status_5xx,
            self.status_other,
        });
        std.debug.print("Errors:         connect={d}, timeout={d}, read/write={d}\n", .{
            self.errors_connect,
            self.errors_timeout,
            self.errors_read_write,
        });
        std.debug.print("Failed latency: {d} samples\n", .{self.failure_latency.count});
        if (self.failure_latency.count > 0) {
            std.debug.print("  Failed Avg/P50/P99/Max: {d:.3}/{d:.3}/{d:.3}/{d:.3} ms\n", .{
                @as(f64, @floatFromInt(self.failure_latency.meanNs())) / 1_000_000.0,
                @as(f64, @floatFromInt(self.failure_latency.percentile(50.0))) / 1_000_000.0,
                @as(f64, @floatFromInt(self.failure_latency.percentile(99.0))) / 1_000_000.0,
                @as(f64, @floatFromInt(self.failure_latency.max_ns)) / 1_000_000.0,
            });
        }

        if (self.requests_completed > 0) {
            const min_ms = @as(f64, @floatFromInt(self.latency.min_ns)) / 1_000_000.0;
            const p50_ms = @as(f64, @floatFromInt(self.latency.percentile(50.0))) / 1_000_000.0;
            const p75_ms = @as(f64, @floatFromInt(self.latency.percentile(75.0))) / 1_000_000.0;
            const p90_ms = @as(f64, @floatFromInt(self.latency.percentile(90.0))) / 1_000_000.0;
            const p99_ms = @as(f64, @floatFromInt(self.latency.percentile(99.0))) / 1_000_000.0;
            const p999_ms = @as(f64, @floatFromInt(self.latency.percentile(99.9))) / 1_000_000.0;
            const max_ms = @as(f64, @floatFromInt(self.latency.max_ns)) / 1_000_000.0;
            const mean_ms = @as(f64, @floatFromInt(self.latency.meanNs())) / 1_000_000.0;

            std.debug.print("-------------------------------------------------------------------\n", .{});
            std.debug.print("Latency Distribution:\n", .{});
            std.debug.print("  Min:          {d:.3} ms\n", .{min_ms});
            std.debug.print("  Avg:          {d:.3} ms\n", .{mean_ms});
            std.debug.print("  P50:          {d:.3} ms\n", .{p50_ms});
            std.debug.print("  P75:          {d:.3} ms\n", .{p75_ms});
            std.debug.print("  P90:          {d:.3} ms\n", .{p90_ms});
            std.debug.print("  P99:          {d:.3} ms\n", .{p99_ms});
            std.debug.print("  P99.9:        {d:.3} ms\n", .{p999_ms});
            std.debug.print("  Max:          {d:.3} ms\n", .{max_ms});

            if (show_latency) {
                std.debug.print("-------------------------------------------------------------------\n", .{});
                std.debug.print("Detailed Percentiles:\n", .{});
                const percentiles = [_]f64{ 10.0, 25.0, 50.0, 75.0, 90.0, 95.0, 99.0, 99.5, 99.9 };
                for (percentiles) |p| {
                    const lat_ms = @as(f64, @floatFromInt(self.latency.percentile(p))) / 1_000_000.0;
                    std.debug.print("  {d:>5.1}%       {d:>9.3} ms\n", .{ p, lat_ms });
                }
            }

            if (self.latency_co.count > 0) {
                const co_min_ms = @as(f64, @floatFromInt(self.latency_co.min_ns)) / 1_000_000.0;
                const co_p50_ms = @as(f64, @floatFromInt(self.latency_co.percentile(50.0))) / 1_000_000.0;
                const co_p75_ms = @as(f64, @floatFromInt(self.latency_co.percentile(75.0))) / 1_000_000.0;
                const co_p90_ms = @as(f64, @floatFromInt(self.latency_co.percentile(90.0))) / 1_000_000.0;
                const co_p99_ms = @as(f64, @floatFromInt(self.latency_co.percentile(99.0))) / 1_000_000.0;
                const co_p999_ms = @as(f64, @floatFromInt(self.latency_co.percentile(99.9))) / 1_000_000.0;
                const co_max_ms = @as(f64, @floatFromInt(self.latency_co.max_ns)) / 1_000_000.0;
                const co_mean_ms = @as(f64, @floatFromInt(self.latency_co.meanNs())) / 1_000_000.0;

                std.debug.print("-------------------------------------------------------------------\n", .{});
                std.debug.print("Latency Distribution (CO Corrected, wait + service):\n", .{});
                std.debug.print("  Min:          {d:.3} ms\n", .{co_min_ms});
                std.debug.print("  Avg:          {d:.3} ms\n", .{co_mean_ms});
                std.debug.print("  P50:          {d:.3} ms\n", .{co_p50_ms});
                std.debug.print("  P75:          {d:.3} ms\n", .{co_p75_ms});
                std.debug.print("  P90:          {d:.3} ms\n", .{co_p90_ms});
                std.debug.print("  P99:          {d:.3} ms\n", .{co_p99_ms});
                std.debug.print("  P99.9:        {d:.3} ms\n", .{co_p999_ms});
                std.debug.print("  Max:          {d:.3} ms\n", .{co_max_ms});
            }
        }
        std.debug.print("===================================================================\n", .{});
        var swallowed_buf: [512]u8 = undefined;
        const swallowed_summary = swallowed.formatNonZero(&swallowed_buf);
        if (swallowed_summary.len > 0) {
            var line_buf: [600]u8 = undefined;
            if (std.fmt.bufPrint(&line_buf, "Warning: swallowed error counts: {s}\n", .{swallowed_summary})) |line| {
                var written: usize = 0;
                while (written < line.len) {
                    const n = std.c.write(2, line[written..].ptr, line.len - written);
                    if (n <= 0) break;
                    written += @intCast(n);
                }
            } else |_| {}
        }
    }

    /// JSON 格式序列化（供自动化压测脚本与报表直接解析，输出至标准输出 STDOUT）
    pub fn printJson(self: *const AggregatedMetrics) void {
        self.printJsonWithEnv(null);
    }

    /// 带环境元数据的 JSON（P3-1）：`environment` 段让报告自证测量条件。
    pub fn printJsonWithEnv(self: *const AggregatedMetrics, env: ?*const environ_mod.Environment) void {
        var env_json_buf: [1024]u8 = undefined;
        var prefix_buf: [1100]u8 = undefined;
        var prefix: []const u8 = "";
        if (env) |e| {
            const ej = e.toJson(&env_json_buf);
            prefix = std.fmt.bufPrint(&prefix_buf, "  \"environment\": {s},\n", .{ej}) catch "";
        }
        self.printJsonParts(prefix);
    }

    fn printJsonParts(self: *const AggregatedMetrics, env_prefix: []const u8) void {
        const min_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.min_ns)) / 1_000_000.0 else 0.0;
        const p50_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.percentile(50.0))) / 1_000_000.0 else 0.0;
        const p90_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.percentile(90.0))) / 1_000_000.0 else 0.0;
        const p99_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.percentile(99.0))) / 1_000_000.0 else 0.0;
        const p999_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.percentile(99.9))) / 1_000_000.0 else 0.0;
        const max_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.max_ns)) / 1_000_000.0 else 0.0;
        const mean_ms = if (self.requests_completed > 0) @as(f64, @floatFromInt(self.latency.meanNs())) / 1_000_000.0 else 0.0;

        const co_min_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.min_ns)) / 1_000_000.0 else 0.0;
        const co_p50_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.percentile(50.0))) / 1_000_000.0 else 0.0;
        const co_p90_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.percentile(90.0))) / 1_000_000.0 else 0.0;
        const co_p99_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.percentile(99.0))) / 1_000_000.0 else 0.0;
        const co_p999_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.percentile(99.9))) / 1_000_000.0 else 0.0;
        const co_max_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.max_ns)) / 1_000_000.0 else 0.0;
        const co_mean_ms = if (self.latency_co.count > 0) @as(f64, @floatFromInt(self.latency_co.meanNs())) / 1_000_000.0 else 0.0;

        // 稀疏桶串（典型 100~300 个非零桶 ≈ 2~4KB）需要独立缓冲，
        // 成功与失败桶分别编码。预留失败直方图的空间，溢出时仍 fail-closed。
        var bucket_buf: [24 * 1024]u8 = undefined;
        const buckets_str = self.latency.writeSparseBuckets(&bucket_buf);
        // 每项最多 4 位索引、20 位计数和两个分隔符。
        var failed_bucket_buf: [LatencyHistogram.BUCKET_COUNT * 26]u8 = undefined;
        const failed_buckets = self.failure_latency.writeSparseBuckets(&failed_bucket_buf);
        const failed_min_ns = if (self.failure_latency.count > 0) self.failure_latency.min_ns else 0;
        const lat_min_ns: u64 = if (self.latency.count > 0) self.latency.min_ns else 0;

        // 单次 bufPrint 最多接受 32 个参数，字段一多必须分段写进同一缓冲。
        // 任一段溢出都 fail-closed（不输出半个 JSON，让门禁看到空输出而失败）。
        var json_buf: [106 * 1024]u8 = undefined;
        var n: usize = 0;

        const part1 = std.fmt.bufPrint(json_buf[n..],
            \\{{
            \\{s}  "threads": {d},
            \\  "connections": {d},
            \\  "streams_per_conn": {d},
            \\  "duration_s": {d:.2},
            \\  "requests_sent": {d},
            \\  "requests_completed": {d},
            \\  "requests_success": {d},
            \\  "requests_failed": {d},
            \\  "requests_aborted_at_stop": {d},
            \\  "requests_inflight": {d},
            \\  "valid": {},
            \\  "aborted": {},
            \\  "validity_reason": "{s}",
            \\  "latency_samples": {d},
            \\  "failed_latency_samples": {d},
            \\  "qps": {d:.2},
            \\  "throughput_mb_s": {d:.2},
            \\  "throughput_bidi_mb_s": {d:.2},
            \\  "bytes_sent": {d},
            \\  "bytes_received": {d},
            \\  "handshake_avg_ms": {d:.2},
            \\  "client_samples": {d},
            \\  "client_saturation": "{s}",
            \\  "client_cpu_pct_peak": {d:.1},
            \\  "client_softnet_drops": {d},
            \\  "client_retrans_segs": {d},
            \\  "client_rss_kb_peak": {d},
            \\  "client_fds_peak": {d},
            \\
        , .{
            env_prefix,
            self.total_workers,
            self.concurrency,
            self.streams_per_conn,
            self.duration_s,
            self.requests_sent,
            self.requests_completed,
            self.status_2xx,
            self.requests_failed,
            self.requests_aborted_at_stop,
            self.requests_inflight,
            self.valid,
            self.aborted,
            self.validity_reason,
            self.latency.count,
            self.failure_latency.count,
            self.qps,
            self.throughput_mb_s,
            self.throughput_bidi_mb_s,
            self.bytes_sent,
            self.bytes_received,
            self.handshake_avg_ms,
            self.client_samples,
            self.client_saturation,
            self.client_cpu_pct_peak,
            self.client_softnet_drops,
            self.client_retrans_segs,
            self.client_rss_kb_peak,
            self.client_fds_peak,
        }) catch {
            std.debug.print("FATAL: printJson overflow writing part1; emitting no JSON — gate must fail-closed.\n", .{});
            return;
        };
        n += part1.len;

        const part2 = std.fmt.bufPrint(json_buf[n..],
            \\  "drain_duration_s": {d:.3},
            \\  "offered_load": {f},
            \\  "generator": {f},
            \\  "worker_cpu_ids": {f},
            \\  "measurement_start_unix_ns": {f},
            \\  "measurement_end_unix_ns": {f},
            \\  "requests_drained_completed": {d},
            \\  "requests_drained_failed": {d},
            \\  "requests_drained_non_2xx": {d},
            \\  "status_2xx": {d},
            \\  "status_3xx": {d},
            \\  "status_4xx": {d},
            \\  "status_5xx": {d},
            \\  "status_other": {d},
            \\  "errors_connect": {d},
            \\  "errors_timeout": {d},
            \\  "errors_read_write": {d},
            \\  "latency_ms": {{
            \\    "min": {d:.3},
            \\    "mean": {d:.3},
            \\    "p50": {d:.3},
            \\    "p90": {d:.3},
            \\    "p99": {d:.3},
            \\    "p999": {d:.3},
            \\    "max": {d:.3}
            \\  }},
            \\
        , .{
            self.drain_duration_s,
            std.json.fmt(offeredLoad(self.target_rate_qps, self.requests_sent, self.duration_s), .{}),
            std.json.fmt(self.generator, .{}),
            std.json.fmt(self.worker_cpu_ids, .{}),
            std.json.fmt(self.measurement_start_unix_ns, .{}),
            std.json.fmt(self.measurement_end_unix_ns, .{}),
            self.requests_drained_completed,
            self.requests_drained_failed,
            self.requests_drained_non_2xx,
            self.status_2xx,
            self.status_3xx,
            self.status_4xx,
            self.status_5xx,
            self.status_other,
            self.errors_connect,
            self.errors_timeout,
            self.errors_read_write,
            min_ms,
            mean_ms,
            p50_ms,
            p90_ms,
            p99_ms,
            p999_ms,
            max_ms,
        }) catch {
            std.debug.print("FATAL: printJson overflow writing part2; emitting no JSON — gate must fail-closed.\n", .{});
            return;
        };
        n += part2.len;

        const part3 = std.fmt.bufPrint(json_buf[n..],
            \\  "latency_co_ms": {{
            \\    "min": {d:.3},
            \\    "mean": {d:.3},
            \\    "p50": {d:.3},
            \\    "p90": {d:.3},
            \\    "p99": {d:.3},
            \\    "p999": {d:.3},
            \\    "max": {d:.3}
            \\  }},
            \\  "latency_stats": {{ "count": {d}, "sum_ns": {d}, "min_ns": {d}, "max_ns": {d} }},
            \\  "latency_buckets": "{s}",
            \\  "failed_latency_stats": {{ "count": {d}, "sum_ns": {d}, "min_ns": {d}, "max_ns": {d} }},
            \\  "failed_latency_buckets": "{s}"
        , .{
            co_min_ms,
            co_mean_ms,
            co_p50_ms,
            co_p90_ms,
            co_p99_ms,
            co_p999_ms,
            co_max_ms,
            self.latency.count,
            self.latency.sum_ns,
            lat_min_ns,
            self.latency.max_ns,
            buckets_str,
            self.failure_latency.count,
            self.failure_latency.sum_ns,
            failed_min_ns,
            self.failure_latency.max_ns,
            failed_buckets,
        }) catch {
            std.debug.print("FATAL: printJson overflow writing part3; emitting no JSON — gate must fail-closed.\n", .{});
            return;
        };
        n += part3.len;

        // per-node 明细数组（仅分布式采集路径非空）。单机路径不进入此分支，
        if (self.per_node) |nodes| {
            if (nodes.len > 0) {
                const nh = std.fmt.bufPrint(json_buf[n..], ",\n  \"nodes\": [\n", .{}) catch {
                    std.debug.print("FATAL: printJson overflow writing nodes header; emitting no JSON — gate must fail-closed.\n", .{});
                    return;
                };
                n += nh.len;
                for (nodes, 0..) |nd, i| {
                    if (i > 0) {
                        const cm = std.fmt.bufPrint(json_buf[n..], ",\n", .{}) catch {
                            std.debug.print("FATAL: printJson overflow writing node separator; emitting no JSON — gate must fail-closed.\n", .{});
                            return;
                        };
                        n += cm.len;
                    }
                    var hb: [160]u8 = undefined;
                    var bb: [160]u8 = undefined;
                    var eb: [1024]u8 = undefined;
                    const host_j = quoteJsonField(&hb, nd.host) orelse {
                        std.debug.print("FATAL: printJson node host too long; emitting no JSON — gate must fail-closed.\n", .{});
                        return;
                    };
                    const bind_j = quoteJsonField(&bb, nd.bind_ip) orelse {
                        std.debug.print("FATAL: printJson node bind_ip too long; emitting no JSON — gate must fail-closed.\n", .{});
                        return;
                    };
                    const err_j: []const u8 = if (nd.error_msg) |m| (quoteJsonField(&eb, m) orelse {
                        std.debug.print("FATAL: printJson node error_msg too long; emitting no JSON — gate must fail-closed.\n", .{});
                        return;
                    }) else "null";
                    const obj = std.fmt.bufPrint(json_buf[n..], "    {{ \"host\": {s}, \"bind_ip\": {s}, \"conns\": {d}, \"success\": {}, \"qps\": {d:.2}, \"p99_ms\": {d:.3}, \"duration_s\": {d:.3}, \"drain_duration_s\": {d:.3}, \"offered_load\": {f}, \"generator\": {f}, \"worker_cpu_ids\": {f}, \"requests_sent\": {d}, \"requests_completed\": {d}, \"requests_failed\": {d}, \"requests_aborted_at_stop\": {d}, \"requests_drained_completed\": {d}, \"requests_drained_failed\": {d}, \"requests_drained_non_2xx\": {d}, \"status_2xx\": {d}, \"errors_connect\": {d}, \"errors_timeout\": {d}, \"errors_read_write\": {d}, \"client_samples\": {d}, \"client_cpu_pct_peak\": {d:.1}, \"client_saturation\": \"{s}\", \"error_msg\": {s} }}", .{
                        host_j,
                        bind_j,
                        nd.conns,
                        nd.success,
                        nd.qps,
                        nd.p99_ms,
                        nd.duration_s,
                        nd.drain_duration_s,
                        std.json.fmt(offeredLoad(nd.target_rate_qps, nd.requests_sent, nd.duration_s), .{}),
                        std.json.fmt(nd.generator, .{}),
                        std.json.fmt(nd.worker_cpu_ids, .{}),
                        nd.requests_sent,
                        nd.requests_completed,
                        nd.requests_failed,
                        nd.requests_aborted_at_stop,
                        nd.requests_drained_completed,
                        nd.requests_drained_failed,
                        nd.requests_drained_non_2xx,
                        nd.status_2xx,
                        nd.errors_connect,
                        nd.errors_timeout,
                        nd.errors_read_write,
                        nd.client_samples,
                        nd.client_cpu_pct_peak,
                        nd.client_saturation,
                        err_j,
                    }) catch {
                        std.debug.print("FATAL: printJson overflow writing node entry; emitting no JSON — gate must fail-closed.\n", .{});
                        return;
                    };
                    n += obj.len;
                }
                const ncl = std.fmt.bufPrint(json_buf[n..], "\n  ]", .{}) catch {
                    std.debug.print("FATAL: printJson overflow closing nodes; emitting no JSON — gate must fail-closed.\n", .{});
                    return;
                };
                n += ncl.len;
            }
        }

        // 根对象收尾：part3 以 "failed_latency_buckets" 行（含结尾换行）结束，这里补 '}'。
        const tail = std.fmt.bufPrint(json_buf[n..], "}}\n", .{}) catch {
            std.debug.print("FATAL: printJson overflow writing closing brace; emitting no JSON — gate must fail-closed.\n", .{});
            return;
        };
        n += tail.len;

        writeStdout(json_buf[0..n]);
    }
};
