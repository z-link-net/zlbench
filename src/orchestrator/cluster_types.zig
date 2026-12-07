//! Shared orchestrator data types (NodeResult, live progress, clock checks).
//! Kept separate from cluster.zig so the execution logic stays reviewable.

const metrics = @import("../stats/metrics.zig");
const timeseries = @import("../report/timeseries.zig");
const Endpoint = @import("../config/config.zig").Endpoint;

pub const NodeResult = struct {
    generator: ?metrics.GeneratorMetrics = null,
    worker_cpu_ids: ?[]?u16 = null,
    endpoint: Endpoint,
    conns: usize,
    success: bool,
    qps: f64 = 0.0,
    mb_s: f64 = 0.0,
    duration_s: f64 = 0.0,
    drain_duration_s: f64 = 0.0,
    requests_sent: u64 = 0,
    requests_completed: u64 = 0,
    requests_failed: u64 = 0,
    requests_aborted_at_stop: u64 = 0,
    requests_drained_completed: u64 = 0,
    requests_drained_failed: u64 = 0,
    requests_drained_non_2xx: u64 = 0,
    bytes_sent: u64 = 0,
    bytes_received: u64 = 0,
    // 远端直方图原始分布：桶必须参与合并，否则聚合分位只能落到 max_ns 兜底
    latency_count: u64 = 0,
    latency_sum_ns: u128 = 0,
    latency_min_ns: u64 = 0,
    latency_max_ns: u64 = 0,
    latency_buckets: ?[]const u8 = null,
    failure_latency: ?metrics.LatencyHistogram = .{},
    /// 远端自报的 valid；聚合阶段与本地守恒检查取 AND
    remote_valid: bool = false,
    /// 远端进程客户端资源采样。CPU 百分比为进程占用，100 表示占满一核。
    client_samples: u64 = 0,
    client_softnet_drops: ?u64 = null,
    client_cpu_pct_peak: f64 = 0.0,
    client_saturation: []const u8 = "unknown",
    status_2xx: u64 = 0,
    status_3xx: u64 = 0,
    status_4xx: u64 = 0,
    status_5xx: u64 = 0,
    status_other: u64 = 0,
    errors_connect: u64 = 0,
    errors_timeout: u64 = 0,
    errors_read_write: u64 = 0,
    p50_ms: f64 = 0.0,
    p90_ms: f64 = 0.0,
    p99_ms: f64 = 0.0,
    max_ms: f64 = 0.0,
    error_msg: ?[]const u8 = null,
};

pub const LiveInterval = struct {
    t_s: f64,
    interval_s: f64,
    qps: f64,
    errors: u64,
    bytes: u64,
    p99_ms: f64,
    outcomes: ?metrics.RequestOutcomes = null,
    requests: ?u64 = null,
    window_start_ns: u64 = 0,
    window_end_ns: u64 = 0,
    rss_kb: ?u64 = null,
    fds: ?u64 = null,
    histogram: ?metrics.LatencyHistogram = null,

    pub fn jsonStringify(self: *const LiveInterval, writer: anytype) !void {
        try writer.write(.{
            .t_s = self.t_s,
            .interval_s = self.interval_s,
            .qps = self.qps,
            .errors = self.errors,
            .bytes = self.bytes,
            .p99_ms = self.p99_ms,
            .outcomes = self.outcomes,
            .requests = self.requests,
            .window_start_ns = self.window_start_ns,
            .window_end_ns = self.window_end_ns,
            .rss_kb = self.rss_kb,
            .fds = self.fds,
        });
    }
};

pub const live_clock_budget_ns = 150_000_000;

pub const ClockCheck = struct {
    min_offset_ns: i64,
    max_offset_ns: i64,
    out_of_budget: bool,
};

pub const LiveEndpoint = struct {
    index: usize,
    host: []const u8,
    bind_ip: []const u8,
    conns: usize,
    state: enum { queued, dispatching, scheduled, running, warming_up, measuring, draining, stopping, disconnected, stopped, failed, completed },
    sample: ?LiveInterval = null,
    sample_received_ns: u64 = 0,
    previous_sample: ?LiveInterval = null,
    sample_loss: ?timeseries.SampleLoss = null,
    previous_sample_received_ns: u64 = 0,
    selected_count: usize = 0,
    clock_check: ?ClockCheck = null,
    clock_status: enum { reference, verified, unverified, out_of_budget } = .unverified,
    clock_probe_count: usize = 0,
};

pub const LiveObserver = struct {
    ctx: *anyopaque,
    publish: *const fn (*anyopaque, LiveEndpoint) void,
    backfill_agent_samples: bool = false,
};
