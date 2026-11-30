const std = @import("std");
pub const procsample = @import("procsample.zig");

/// 客户端饱和判定的严重程度。
/// * none：发压机还有余量，吞吐数字可以当作被测系统（SUT）的能力
/// * warning：已接近天花板，数字仍可参考但需要标注
/// * critical：发压机先撞墙——此时 QPS/p99 反映的是客户端瓶颈，不能当 SUT 结论
pub const Level = enum { none, warning, critical };

pub const Limits = struct {
    /// CPU 阈值按"核数 × 比例"判定：cpu_pct 的口径是 100 = 占满 1 核
    cpu_ratio_warn: f64 = 0.90,
    cpu_ratio_crit: f64 = 0.98,
    /// 需要连续多少个区间摸到 critical 阈值才算持续饱和（过滤启动抖动）
    cpu_streak: u32 = 2,
    /// softnet drop 速率（个/秒）
    drop_rate_warn: f64 = 1.0,
    drop_rate_crit: f64 = 1000.0,
    /// 重传段占已完成请求的比例（%）
    retrans_pct_warn: f64 = 0.05,
    retrans_pct_crit: f64 = 0.5,
    /// fd 用量比例（相对 RLIMIT_NOFILE）
    fd_ratio_warn: f64 = 0.85,
    fd_ratio_crit: f64 = 0.95,
};

/// 一个区间的输入。刻意只依赖基本类型，避免与 runner 形成循环 import。
pub const Sample = struct {
    interval_s: f64 = 0,
    delta_requests: u64 = 0,
    cpu_pct: f64 = 0,
    rss_kb: u64 = 0,
    fds: u64 = 0,
    softnet_drops: u64 = 0,
    retrans_segs: u64 = 0,
};

pub fn levelName(level: Level) []const u8 {
    return switch (level) {
        .none => "none",
        .warning => "warning",
        .critical => "critical",
    };
}

/// 判定原因 token（直接进 validity_reason，机器可读、稳定）。
pub fn reasonToken(level: Level, why: Why) []const u8 {
    if (level == .none) return "valid";
    return switch (why) {
        .cpu => "client_cpu_saturated",
        .drops => "client_softnet_drops",
        .retrans => "client_retransmissions",
        .fds => "client_fd_exhaustion",
        .none => "client_saturated",
    };
}

pub const Why = enum { none, cpu, drops, retrans, fds };

/// 客户端饱和监控器：吃区间采样，出结论。
///
/// 为什么必须做：压测最常见的误判是"客户端已经跑满、QPS 曲线压平"，
/// 而服务端指标（CPU/内存）看起来很闲。如果不显式检测，报告会把客户端天花板
/// 写成服务端容量上限。
pub const Monitor = struct {
    limits: Limits = .{},
    include_tcp_retrans: bool = true,
    cores: f64 = 1,
    fd_limit: u64 = 0,

    samples: u64 = 0,
    measured_s: f64 = 0,
    total_requests: u64 = 0,

    cpu_pct_peak: f64 = 0,
    cpu_hi_streak: u32 = 0,
    cpu_hi_max_streak: u32 = 0,
    worker_cpu_pct: f64 = 0,
    worker_cpu_window_s: f64 = 0,
    rss_kb_peak: u64 = 0,
    fds_peak: u64 = 0,

    /// softnet drop / retrans 是内核累计计数器，只有首末差值有意义
    first_drops: ?u64 = null,
    last_drops: u64 = 0,
    first_retrans: ?u64 = null,
    last_retrans: u64 = 0,

    drop_rate_hz: f64 = 0,
    retrans_pct: f64 = 0,

    pub fn init(include_tcp_retrans: bool) Monitor {
        var m = Monitor{ .include_tcp_retrans = include_tcp_retrans };
        const sampler = procsample.Sampler.init();
        m.cores = sampler.cores;
        m.fd_limit = procsample.fdLimit();
        return m;
    }

    pub fn observe(self: *Monitor, s: Sample) void {
        self.samples += 1;
        if (s.interval_s > 0) self.measured_s += s.interval_s;
        self.total_requests +|= s.delta_requests;

        if (s.cpu_pct > self.cpu_pct_peak) self.cpu_pct_peak = s.cpu_pct;
        const cpu_warn = self.cores * 100.0 * self.limits.cpu_ratio_warn;
        const cpu_crit = self.cores * 100.0 * self.limits.cpu_ratio_crit;
        if (s.cpu_pct >= cpu_crit) {
            self.cpu_hi_streak += 1;
            if (self.cpu_hi_streak > self.cpu_hi_max_streak) self.cpu_hi_max_streak = self.cpu_hi_streak;
        } else if (s.cpu_pct < cpu_warn) {
            self.cpu_hi_streak = 0;
        }

        if (s.rss_kb > self.rss_kb_peak) self.rss_kb_peak = s.rss_kb;
        if (s.fds > self.fds_peak) self.fds_peak = s.fds;

        if (self.first_drops == null) self.first_drops = s.softnet_drops;
        self.last_drops = s.softnet_drops;
        if (self.first_retrans == null) self.first_retrans = s.retrans_segs;
        self.last_retrans = s.retrans_segs;

        // 速率在每次 observe 后重算：区间边界由调用方决定，这里只做除法
        if (self.measured_s > 0) {
            const d_drops = self.last_drops -| (self.first_drops orelse self.last_drops);
            self.drop_rate_hz = @as(f64, @floatFromInt(d_drops)) / self.measured_s;
        }
        if (self.total_requests > 0) {
            const d_retrans = self.last_retrans -| (self.first_retrans orelse self.last_retrans);
            self.retrans_pct = @as(f64, @floatFromInt(d_retrans)) * 100.0 / @as(f64, @floatFromInt(self.total_requests));
        }
    }

    fn fdRatio(self: *const Monitor) f64 {
        if (self.fd_limit == 0) return 0;
        return @as(f64, @floatFromInt(self.fds_peak)) / @as(f64, @floatFromInt(self.fd_limit));
    }

    pub fn observeWorkerWindow(self: *Monitor, cpu_pct: f64, duration_s: f64) void {
        self.worker_cpu_pct = cpu_pct;
        self.worker_cpu_window_s = duration_s;
    }

    pub fn applyTo(self: *Monitor, agg: *@import("metrics.zig").AggregatedMetrics) void {
        self.observeWorkerWindow(agg.generator.worker_cpu_max_pct, agg.generator.busiest_worker_window_s);
        agg.client_samples = self.samples;
        const severity = self.level();
        agg.client_saturation = levelName(severity);
        agg.client_cpu_pct_peak = self.cpu_pct_peak;
        agg.client_softnet_drops = self.last_drops -| (self.first_drops orelse 0);
        agg.client_retrans_segs = self.last_retrans -| (self.first_retrans orelse 0);
        agg.client_rss_kb_peak = self.rss_kb_peak;
        agg.client_fds_peak = self.fds_peak;
        if (severity == .critical and agg.valid) {
            agg.valid = false;
            agg.validity_reason = reasonToken(severity, self.why());
        }
    }

    fn workerCpuCritical(self: *const Monitor) bool {
        // A full-window reading must cover at least the usual consecutive one-second samples.
        return self.worker_cpu_window_s >= @as(f64, @floatFromInt(self.limits.cpu_streak)) and
            self.worker_cpu_pct >= 100.0 * self.limits.cpu_ratio_crit;
    }

    pub fn level(self: *const Monitor) Level {
        if (self.samples == 0 and self.worker_cpu_window_s <= 0) return .none;
        const cpu_crit = self.cpu_hi_max_streak >= self.limits.cpu_streak or self.workerCpuCritical();
        if (cpu_crit or
            self.drop_rate_hz >= self.limits.drop_rate_crit or
            (self.include_tcp_retrans and self.retrans_pct >= self.limits.retrans_pct_crit) or
            self.fdRatio() >= self.limits.fd_ratio_crit)
        {
            return .critical;
        }
        const cpu_warn = self.cpu_pct_peak >= self.cores * 100.0 * self.limits.cpu_ratio_warn or
            self.worker_cpu_pct >= 100.0 * self.limits.cpu_ratio_warn;
        if (cpu_warn or
            self.drop_rate_hz >= self.limits.drop_rate_warn or
            (self.include_tcp_retrans and self.retrans_pct >= self.limits.retrans_pct_warn) or
            self.fdRatio() >= self.limits.fd_ratio_warn)
        {
            return .warning;
        }
        return .none;
    }

    /// 触发判定的主因（用于 validity_reason 与报告里的一句话解释）。
    pub fn why(self: *const Monitor) Why {
        var best: Why = .none;
        var best_score: f64 = 0;
        // 每项按"达到阈值的倍数"打分，取最严重的一项——比固定优先级更能反映主因
        const cpu_crit = self.cores * 100.0 * self.limits.cpu_ratio_crit;
        if (cpu_crit > 0 and self.cpu_hi_max_streak >= self.limits.cpu_streak) {
            best = .cpu;
            best_score = self.cpu_pct_peak / cpu_crit;
        }
        if (self.workerCpuCritical()) {
            best = .cpu;
            best_score = @max(best_score, self.worker_cpu_pct / (100.0 * self.limits.cpu_ratio_crit));
        }
        if (self.limits.drop_rate_crit > 0) {
            const score = self.drop_rate_hz / self.limits.drop_rate_crit;
            if (score > best_score) {
                best = .drops;
                best_score = score;
            }
        }
        if (self.include_tcp_retrans and self.limits.retrans_pct_crit > 0) {
            const score = self.retrans_pct / self.limits.retrans_pct_crit;
            if (score > best_score) {
                best = .retrans;
                best_score = score;
            }
        }
        if (self.limits.fd_ratio_crit > 0) {
            const score = self.fdRatio() / self.limits.fd_ratio_crit;
            if (score > best_score) {
                best = .fds;
            }
        }
        return best;
    }

    /// 一行人类可读摘要（报告/控制台用）。
    pub fn summary(self: *const Monitor, buf: []u8) []const u8 {
        const fd_limit_txt: u64 = self.fd_limit;
        return std.fmt.bufPrint(buf, "{s}: cpu {d:.0}%/{d:.0}%, busiest worker {d:.0}%, drops {d:.0}/s, retrans {d:.3}%, rss {d} MB, fds {d}/{d}", .{
            levelName(self.level()),
            self.cpu_pct_peak,
            self.cores * 100.0,
            self.worker_cpu_pct,
            self.drop_rate_hz,
            self.retrans_pct,
            self.rss_kb_peak / 1024,
            self.fds_peak,
            fd_limit_txt,
        }) catch "unavailable";
    }
};

test "saturation: cpu ceiling needs consecutive critical intervals" {
    var m = Monitor{ .cores = 4 };
    m.limits.cpu_streak = 2;
    // 一次尖峰不足以判定（启动抖动/编译噪声）
    m.observe(.{ .interval_s = 1, .cpu_pct = 399, .delta_requests = 100 });
    try std.testing.expectEqual(Level.warning, m.level());
    // 连续第二次才 critical
    m.observe(.{ .interval_s = 1, .cpu_pct = 399, .delta_requests = 100 });
    try std.testing.expectEqual(Level.critical, m.level());
    try std.testing.expectEqual(Why.cpu, m.why());
    try std.testing.expectEqualStrings("client_cpu_saturated", reasonToken(m.level(), m.why()));
}

test "saturation: a sustained busy worker is visible below the process CPU ceiling" {
    var m = Monitor{ .cores = 8 };
    m.observe(.{ .interval_s = 1, .cpu_pct = 105, .delta_requests = 100 });
    m.observeWorkerWindow(99, 1);
    try std.testing.expectEqual(Level.warning, m.level());
    m.observeWorkerWindow(99, 3);
    try std.testing.expectEqual(Level.critical, m.level());
    try std.testing.expectEqual(Why.cpu, m.why());
}

test "saturation: idle client is not saturated" {
    var m = Monitor{ .cores = 16 };
    m.observe(.{ .interval_s = 1, .cpu_pct = 40, .delta_requests = 5000, .rss_kb = 20000, .fds = 64 });
    m.observe(.{ .interval_s = 1, .cpu_pct = 55, .delta_requests = 5000, .rss_kb = 20000, .fds = 64 });
    try std.testing.expectEqual(Level.none, m.level());
    try std.testing.expectEqualStrings("valid", reasonToken(m.level(), m.why()));
}

test "saturation: softnet drops alone can saturate the client" {
    var m = Monitor{ .cores = 16 };
    m.observe(.{ .interval_s = 1, .cpu_pct = 10, .delta_requests = 1000, .softnet_drops = 0, .retrans_segs = 0 });
    m.observe(.{ .interval_s = 1, .cpu_pct = 12, .delta_requests = 1000, .softnet_drops = 5000, .retrans_segs = 0 });
    try std.testing.expectEqual(Level.critical, m.level());
    try std.testing.expectEqual(Why.drops, m.why());
    // 两个区间共 2s，drop 增量 5000 → 2500/s
    try std.testing.expectApproxEqAbs(@as(f64, 2500.0), m.drop_rate_hz, 1e-6);
}

test "saturation: retransmission ratio is computed against completed requests" {
    var m = Monitor{ .cores = 16 };
    m.observe(.{ .interval_s = 1, .delta_requests = 1000, .retrans_segs = 100 });
    m.observe(.{ .interval_s = 1, .delta_requests = 1000, .retrans_segs = 200 });
    // 差值 100 重传 / 2000 请求 = 5%
    try std.testing.expectApproxEqAbs(@as(f64, 5.0), m.retrans_pct, 1e-9);
    try std.testing.expectEqual(Level.critical, m.level());
    try std.testing.expectEqual(Why.retrans, m.why());
}

test "saturation: H3 keeps TCP retransmission evidence without using it as a gate" {
    var m = Monitor{ .include_tcp_retrans = false };
    m.observe(.{ .interval_s = 1, .delta_requests = 17, .retrans_segs = 100 });
    m.observe(.{ .interval_s = 1, .delta_requests = 17, .retrans_segs = 200 });
    try std.testing.expectEqual(@as(u64, 100), m.last_retrans - m.first_retrans.?);
    try std.testing.expectEqual(Level.none, m.level());
    try std.testing.expectEqual(Why.none, m.why());
    m.observe(.{ .interval_s = 1, .delta_requests = 17, .retrans_segs = 200, .softnet_drops = 5000 });
    try std.testing.expectEqual(Level.critical, m.level());
    try std.testing.expectEqual(Why.drops, m.why());
}

test "saturation: fd exhaustion is judged against the rlimit" {
    var m = Monitor{ .cores = 16, .fd_limit = 1000 };
    m.observe(.{ .interval_s = 1, .cpu_pct = 10, .delta_requests = 10, .fds = 960 });
    try std.testing.expectEqual(Level.critical, m.level());
    try std.testing.expectEqual(Why.fds, m.why());
}

test "saturation: no samples means no verdict" {
    const m = Monitor{ .cores = 8 };
    try std.testing.expectEqual(Level.none, m.level());
    var buf: [192]u8 = undefined;
    try std.testing.expectEqualStrings("none: cpu 0%/800%, busiest worker 0%, drops 0/s, retrans 0.000%, rss 0 MB, fds 0/0", m.summary(&buf));
}
