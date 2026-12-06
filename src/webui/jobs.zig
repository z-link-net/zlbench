const std = @import("std");
pub const cli = @import("../cli.zig");
pub const runner = @import("../scenarios/runner.zig");
pub const cluster = @import("../orchestrator/cluster.zig");
pub const metrics_mod = @import("../stats/metrics.zig");
pub const time = @import("../stats/time.zig");
pub const security = @import("../security/guard.zig");
const job_store = @import("job_store.zig");
const http_util = @import("http_util.zig");
const live_aggregate = @import("live_aggregate.zig");
const soak_report = @import("soak_report.zig");
const saturation = @import("../stats/saturation.zig");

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
const futex = @import("futex.zig");
const jobs = @import("jobs.zig");
const FutexMutex = futex.FutexMutex;
pub const JobStatus = enum {
    QUEUED,
    RUNNING,
    COMPLETED,
    FAILED,
    CANCELLED,

    pub fn asString(self: JobStatus) []const u8 {
        return switch (self) {
            .QUEUED => "QUEUED",
            .RUNNING => "RUNNING",
            .COMPLETED => "COMPLETED",
            .FAILED => "FAILED",
            .CANCELLED => "CANCELLED",
        };
    }
};

pub const BenchmarkJob = struct {
    job_id_buf: [32]u8 = [_]u8{0} ** 32,
    job_id_len: usize = 0,
    project_buf: [64]u8 = [_]u8{0} ** 64,
    project_len: usize = 0,
    target_url_buf: [256]u8 = [_]u8{0} ** 256,
    target_url_len: usize = 0,
    scenario_buf: [32]u8 = [_]u8{0} ** 32,
    scenario_len: usize = 0,
    protocol_buf: [16]u8 = [_]u8{0} ** 16,
    protocol_len: usize = 0,
    concurrency: usize = 1000,
    duration_s: f64 = 10.0,
    max_p99_ms: f64 = 25.0,
    min_qps: f64 = 100.0,
    max_error_rate: f64 = 0.5,
    status: JobStatus = .QUEUED,
    sla_pass: bool = false,
    sample_valid: ?bool = null,
    reason_buf: [96]u8 = undefined,
    reason_len: usize = 0,
    qps: f64 = 0.0,
    mb_s: f64 = 0.0,
    p50_ms: f64 = 0.0,
    p90_ms: f64 = 0.0,
    p99_ms: f64 = 0.0,
    errors: u64 = 0,
    error_rate_pct: f64 = 0.0,
    knee_conns: usize = 0,
    safe_conns: usize = 0,
    total_requests: u64 = 0,
    elapsed_s: f64 = 0.0,
    created_at_s: i64 = 0,
    last_agg: ?metrics_mod.AggregatedMetrics = null,
    endpoint_json: ?[]u8 = null,
    run_config_json: ?[]u8 = null,
    soak_json: ?[]u8 = null,
    soak_verdict: ?soak_report.Verdict = null,
    overall_sla_pass: ?bool = null,

    pub fn protocol(self: *const BenchmarkJob) []const u8 {
        return self.protocol_buf[0..self.protocol_len];
    }

    pub fn reportMetrics(self: *const BenchmarkJob) metrics_mod.AggregatedMetrics {
        if (self.last_agg) |stored| {
            var agg = stored;
            agg.validity_reason = self.validityReason();
            return agg;
        }
        return .{
            .concurrency = self.concurrency,
            .duration_s = self.elapsed_s,
            .qps = self.qps,
            .valid = self.sample_valid orelse false,
            .validity_reason = self.validityReason(),
            .aborted = self.status == .CANCELLED,
        };
    }

    pub fn validityReason(self: *const BenchmarkJob) []const u8 {
        return self.reason_buf[0..self.reason_len];
    }

    pub fn id(self: *const BenchmarkJob) []const u8 {
        return self.job_id_buf[0..self.job_id_len];
    }
    pub fn project(self: *const BenchmarkJob) []const u8 {
        return if (self.project_len > 0) self.project_buf[0..self.project_len] else "default-project";
    }
    pub fn targetUrl(self: *const BenchmarkJob) []const u8 {
        return self.target_url_buf[0..self.target_url_len];
    }
    pub fn scenario(self: *const BenchmarkJob) []const u8 {
        return if (self.scenario_len > 0) self.scenario_buf[0..self.scenario_len] else "blast";
    }
};

pub const MAX_JOBS = 32;

pub const WebUiState = struct {
    lock: FutexMutex = .{},
    running: bool = false,
    stop_requested: std.atomic.Value(bool) = .init(false),
    live_sample: ?runner.ProgressSample = null,
    live_phase: ?runner.Phase = null,
    live_endpoints: std.ArrayListUnmanaged(cluster.LiveEndpoint) = .empty,
    live_clock_out_of_budget: bool = false,
    soak: ?soak_report.Tracker = null,

    jobs: [MAX_JOBS]BenchmarkJob = [_]BenchmarkJob{.{}} ** MAX_JOBS,
    job_count: usize = 0,
    next_id: usize = 1001,
    next_slot: usize = 0,

    /// 在环形队列中分配下一个任务槽位
    pub fn allocateJobSlot(self: *WebUiState) struct { job: *BenchmarkJob, job_num: usize, slot: usize } {
        const job_num = self.next_id;
        self.next_id += 1;
        const slot = self.next_slot;
        self.next_slot = (self.next_slot + 1) % MAX_JOBS;
        if (self.job_count < MAX_JOBS) self.job_count += 1;
        return .{ .job = &self.jobs[slot], .job_num = job_num, .slot = slot };
    }

    /// 获取环形队列中最新插入的任务
    pub fn latestJob(self: *const WebUiState) ?*const BenchmarkJob {
        if (self.job_count == 0) return null;
        const slot = (self.next_slot + MAX_JOBS - 1) % MAX_JOBS;
        return &self.jobs[slot];
    }
};

pub var global_ui_state = WebUiState{};

/// 任务历史落盘路径（评审 P2-9）。首次使用时解析 ZLBENCH_JOB_STORE，之后只读。
/// 任务历史落盘路径（评审 P2-9）。首次使用时解析 ZLBENCH_JOB_STORE，之后只读。
pub var g_store_path_buf: [512]u8 = undefined;
pub var g_store_path_len: usize = 0;

pub fn jobStorePath() []const u8 {
    if (g_store_path_len == 0) g_store_path_len = job_store.pathFromEnv(&g_store_path_buf).len;
    return g_store_path_buf[0..g_store_path_len];
}

pub fn nowSec() i64 {
    return @intCast(@divTrunc(time.wallNs(), 1_000_000_000));
}

pub fn storeStatusOf(st: JobStatus) job_store.Status {
    return switch (st) {
        .QUEUED => .QUEUED,
        .RUNNING => .RUNNING,
        .COMPLETED => .COMPLETED,
        .FAILED => .FAILED,
        .CANCELLED => .CANCELLED,
    };
}

/// 内存态 job → 落盘记录（纯函数，便于单测）
/// 内存态 job → 落盘记录（纯函数，便于单测）
pub fn recordOfJob(j: *const BenchmarkJob) job_store.Record {
    return .{
        .job_id = j.id(),
        .project = j.project(),
        .target_url = j.targetUrl(),
        .scenario = j.scenario(),
        .protocol = j.protocol(),
        .status = storeStatusOf(j.status),
        .sla_pass = j.sla_pass,
        .sample_valid = j.sample_valid,
        .validity_reason = j.validityReason(),
        .concurrency = j.concurrency,
        .duration_s = j.duration_s,
        .qps = j.qps,
        .p50_ms = j.p50_ms,
        .p90_ms = j.p90_ms,
        .p99_ms = j.p99_ms,
        .mb_s = j.mb_s,
        .error_rate_pct = j.error_rate_pct,
        .report = j.last_agg,
        .endpoint_json = j.endpoint_json,
        .run_config_json = j.run_config_json,
        .soak_json = j.soak_json,
        .soak_verdict = j.soak_verdict,
        .overall_sla_pass = j.overall_sla_pass,
        .errors = j.errors,
        .total_requests = j.total_requests,
        .elapsed_s = j.elapsed_s,
        .created_at_s = j.created_at_s,
    };
}

/// 落盘一条任务状态。必须持锁调用：读的是 job 的固定缓冲，
/// 与状态写入同锁才不会记成"半新半旧"。落盘点都在任务创建/终态这种低频路径，
/// 单行 <1KB 的 O_APPEND 写不会把临界区拉长到有意义的程度。
/// 落盘一条任务状态。必须持锁调用：读的是 job 的固定缓冲，
/// 与状态写入同锁才不会记成"半新半旧"。落盘点都在任务创建/终态这种低频路径，
/// 单行 <1KB 的 O_APPEND 写不会把临界区拉长到有意义的程度。
pub fn persistJobLocked(j: *const BenchmarkJob) void {
    job_store.append(jobStorePath(), recordOfJob(j));
}

/// 落盘记录 → 内存 job（纯搬运）。字段超长返回 false，由调用方决定跳过——
/// 与 putFixedField 的"拒绝而非截断"同一口径。
/// 落盘记录 → 内存 job（纯搬运）。字段超长返回 false，由调用方决定跳过——
/// 与 putFixedField 的"拒绝而非截断"同一口径。
pub fn fillJobFromRecord(j: *BenchmarkJob, r: *const job_store.Record) bool {
    if (!putFixedField(&j.job_id_buf, &j.job_id_len, r.job_id) or
        !putFixedField(&j.project_buf, &j.project_len, r.project) or
        !putFixedField(&j.target_url_buf, &j.target_url_len, r.target_url) or
        !putFixedField(&j.scenario_buf, &j.scenario_len, r.scenario) or
        !putFixedField(&j.reason_buf, &j.reason_len, r.validity_reason) or
        !putFixedField(&j.protocol_buf, &j.protocol_len, r.protocol)) return false;
    j.concurrency = r.concurrency;
    j.duration_s = r.duration_s;
    j.qps = r.qps;
    j.p50_ms = r.p50_ms;
    j.p90_ms = r.p90_ms;
    j.p99_ms = r.p99_ms;
    j.mb_s = r.mb_s;
    j.error_rate_pct = r.error_rate_pct;
    j.errors = r.errors;
    j.total_requests = r.total_requests;
    j.elapsed_s = r.elapsed_s;
    j.created_at_s = r.created_at_s;
    j.sla_pass = r.sla_pass;
    j.soak_verdict = r.soak_verdict;
    j.overall_sla_pass = r.overall_sla_pass;
    j.sample_valid = r.sample_valid;
    // 上一个进程已经没了：非终态事实上就是没跑完，绝不能显示成"还在跑"
    j.status = switch (r.status) {
        .QUEUED, .RUNNING, .FAILED => .FAILED,
        .COMPLETED => .COMPLETED,
        .CANCELLED => .CANCELLED,
    };
    j.last_agg = r.report;
    if (j.last_agg) |*agg| {
        // Backed by the parsed record, whose arena is freed after recovery.
        agg.validity_reason = "restored";
        agg.client_saturation = if (std.mem.eql(u8, agg.client_saturation, "critical"))
            "critical"
        else if (std.mem.eql(u8, agg.client_saturation, "warning"))
            "warning"
        else
            "none";
        agg.per_node = null;
        agg.worker_cpu_ids = null;
    }
    return true;
}

const BaselineChange = enum { pin, unpin };
var baseline_lock: FutexMutex = .{};

fn baselinePath(allocator: std.mem.Allocator) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}.baselines.json", .{jobStorePath()});
}

pub fn loadBaselines(allocator: std.mem.Allocator) ![]job_store.Record {
    const path = try baselinePath(allocator);
    defer allocator.free(path);
    return job_store.loadBaselines(allocator, path);
}

/// Caller owns the snapshot arena.
pub fn snapshotJob(allocator: std.mem.Allocator, id: []const u8) !?BenchmarkJob {
    {
        global_ui_state.lock.lock();
        defer global_ui_state.lock.unlock();
        for (global_ui_state.jobs[0..global_ui_state.job_count]) |*job| {
            if (!std.mem.eql(u8, job.id(), id)) continue;
            var snapshot = job.*;
            inline for (.{ "endpoint_json", "run_config_json", "soak_json" }) |field| {
                if (@field(job, field)) |json| @field(snapshot, field) = try allocator.dupe(u8, json);
            }
            return snapshot;
        }
    }
    const records = try loadBaselines(allocator);
    defer job_store.freeRecords(allocator, records);
    for (records) |*record| {
        if (!std.mem.eql(u8, record.job_id, id)) continue;
        var snapshot: BenchmarkJob = .{};
        if (!fillJobFromRecord(&snapshot, record)) return error.InvalidBaseline;
        inline for (.{ "endpoint_json", "run_config_json", "soak_json" }) |field| {
            if (@field(record, field)) |json| @field(snapshot, field) = try allocator.dupe(u8, json);
        }
        return snapshot;
    }
    return null;
}

pub fn changeBaseline(allocator: std.mem.Allocator, id: []const u8, change: BaselineChange) !void {
    baseline_lock.lock();
    defer baseline_lock.unlock();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const path = try baselinePath(scratch);
    const records = try job_store.loadBaselines(scratch, path);
    var next: std.ArrayListUnmanaged(job_store.Record) = .empty;
    for (records) |record| {
        if (std.mem.eql(u8, record.job_id, id)) {
            if (change == .pin) return;
            continue;
        }
        try next.append(scratch, record);
    }
    if (change == .pin) {
        const job = (try snapshotJob(scratch, id)) orelse return error.JobNotFound;
        if (job.status != .COMPLETED or job.sample_valid != true or job.last_agg == null) return error.InvalidBaseline;
        if (next.items.len >= job_store.max_baselines) return error.BaselineLimit;
        try next.append(scratch, recordOfJob(&job));
    } else if (next.items.len == records.len) {
        return;
    }
    try job_store.writeBaselines(scratch, path, next.items);
}

/// 启动回放（评审 P2-9）：把落盘历史灌回内存队列，重启后面板不再是空白，
/// 被杀掉的异步任务也留下 FAILED 痕迹而不是凭空消失。返回恢复条数。
///
/// 落盘的是事件流：同一个 job 会有多行（RUNNING、终态）。回放必须按 job_id
/// 归并，否则一个任务会在历史里显示成两条，且第一条还挂着过期的 RUNNING 态。
/// 启动回放（评审 P2-9）：把落盘历史灌回内存队列，重启后面板不再是空白，
/// 被杀掉的异步任务也留下 FAILED 痕迹而不是凭空消失。返回恢复条数。
///
/// 落盘的是事件流：同一个 job 会有多行（RUNNING、终态）。回放必须按 job_id
/// 归并，否则一个任务会在历史里显示成两条，且第一条还挂着过期的 RUNNING 态。
pub fn restoreJobHistory(allocator: std.mem.Allocator) usize {
    const recs = job_store.loadTail(allocator, jobStorePath(), job_store.MAX_RESTORE) catch |err| switch (err) {
        error.NotFound => allocator.alloc(job_store.Record, 0) catch return 0,
        else => blk: {
            std.debug.print("WARN: 任务历史读取失败（{s}），本轮从空历史开始\n", .{@errorName(err)});
            break :blk allocator.alloc(job_store.Record, 0) catch return 0;
        },
    };
    defer job_store.freeRecords(allocator, recs);
    const baselines = loadBaselines(allocator) catch |err| blk: {
        std.debug.print("WARN: 基线归档读取失败（{s}）\n", .{@errorName(err)});
        break :blk allocator.alloc(job_store.Record, 0) catch return 0;
    };
    defer job_store.freeRecords(allocator, baselines);

    jobs.global_ui_state.lock.lock();
    defer jobs.global_ui_state.lock.unlock();
    // 防御：只在冷启动回放，否则会把正在跑的任务历史打乱
    if (jobs.global_ui_state.job_count != 0) return 0;

    var filled: usize = 0;
    var skipped: usize = 0;
    var max_seq: usize = 1000;
    for (baselines) |record| {
        if (job_store.seqOf(record.job_id)) |sq| max_seq = @max(max_seq, @as(usize, @intCast(sq)));
    }
    for (recs) |*r| {
        // 同 id 已有条目 → 就地覆盖（记录按旧→新遍历，后写的终态自然胜出）
        var target: ?*BenchmarkJob = null;
        for (0..global_ui_state.job_count) |i| {
            if (std.mem.eql(u8, jobs.global_ui_state.jobs[i].id(), r.job_id)) {
                target = &jobs.global_ui_state.jobs[i];
                break;
            }
        }
        const is_new = target == null;
        if (is_new) {
            if (jobs.global_ui_state.job_count >= MAX_JOBS) break;
            target = &jobs.global_ui_state.jobs[jobs.global_ui_state.job_count];
        }
        if (!fillJobFromRecord(target.?, r)) {
            skipped += 1;
            continue;
        }
        if (target.?.endpoint_json) |old| std.heap.page_allocator.free(old);
        target.?.endpoint_json = restoreEndpointJson(allocator, r.endpoint_json);
        if (target.?.run_config_json) |old| std.heap.page_allocator.free(old);
        target.?.run_config_json = if (r.run_config_json) |source| restoreRunConfig(allocator, source) else null;
        if (target.?.soak_json) |old| std.heap.page_allocator.free(old);
        target.?.soak_json = if (r.soak_json) |source| restoreSoakReport(allocator, source) else null;
        if (is_new) {
            jobs.global_ui_state.job_count += 1;
            filled += 1;
        }
        if (job_store.seqOf(r.job_id)) |sq| max_seq = @max(max_seq, @as(usize, @intCast(sq)));
    }
    // id 续接：重启后新任务不能复用历史里出现过的 job_id
    jobs.global_ui_state.next_id = max_seq + 1;
    jobs.global_ui_state.next_slot = filled % MAX_JOBS;
    if (skipped > 0) std.debug.print("WARN: 任务历史有 {d} 条字段超长被跳过（未截断）\n", .{skipped});
    return filled;
}

fn restoreEndpointJson(allocator: std.mem.Allocator, json: ?[]const u8) ?[]u8 {
    const source = json orelse return null;
    const parsed = std.json.parseFromSlice([]const metrics_mod.PerNodeMetric, allocator, source, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    defer parsed.deinit();
    return std.heap.page_allocator.dupe(u8, source) catch null;
}

fn restoreRunConfig(allocator: std.mem.Allocator, source: []const u8) ?[]u8 {
    const parsed = std.json.parseFromSlice(SavedRun, allocator, source, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value.version != 1) return null;
    return std.heap.page_allocator.dupe(u8, source) catch null;
}

fn restoreSoakReport(allocator: std.mem.Allocator, source: []const u8) ?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, source, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    return std.heap.page_allocator.dupe(u8, source) catch null;
}

/// 并发请求计数器：限制同时处理的客户端连接数，防止恶意/误操作耗尽 fd/线程资源。
/// 上限可通过环境变量 ZLBENCH_MAX_CONCURRENT 覆盖（默认 64）。
/// P3-6: 落库前先校验字段不超过 BenchmarkJob 定长缓冲容量，
/// 避免 target_url/project/scenario 被静默截断致报表与实际压测目标不一致（fail-closed）。
/// 写入定长槽：超长返回 false，调用方必须拒绝该 job 而不是静默截断
/// （评审 P3-14）——被截断的 job_id / target_url 会让 GET /api/jobs/<id> 与审计记录对不上号。
pub fn putFixedField(dst: []u8, len: *usize, src: []const u8) bool {
    if (src.len > dst.len) return false;
    @memcpy(dst[0..src.len], src);
    len.* = src.len;
    return true;
}

pub fn jobSpecTooLong(spec: ParsedJobSpec) ?[]const u8 {
    const proto = comptime std.mem.zeroes(BenchmarkJob);
    if (spec.sut_id) |id| if (id.len > 128) return "sut_id";
    if (spec.target_url.len > proto.target_url_buf.len) return "target_url";
    if (spec.project.len > proto.project_buf.len) return "project";
    if (spec.scenario.len > proto.scenario_buf.len) return "scenario";
    return null;
}

/// b5f: 目标白名单 + 云元数据地址拦截。返回 null 表示放行，否则是拒绝原因。
/// 拒绝原因必须回给调用方——CI 里只看到 "400" 无法定位是哪里配错了。
/// b5f: 目标白名单 + 云元数据地址拦截。返回 null 表示放行，否则是拒绝原因。
/// 拒绝原因必须回给调用方——CI 里只看到 "400" 无法定位是哪里配错了。
pub fn targetRejection(url: []const u8) ?[]const u8 {
    return switch (security.checkTarget(url, security.envAllowlist())) {
        .allowed => null,
        .bad_scheme => "unsupported scheme (expect http/https/ws/wss/grpc/grpcs)",
        .metadata_endpoint => "cloud metadata / link-local endpoint is blocked",
        .not_allowlisted => "target host not in ZLBENCH_TARGET_ALLOWLIST",
    };
}

fn prepareConfig(allocator: std.mem.Allocator, spec: ParsedJobSpec) !cli.Config {
    const concurrency = spec.concurrency;
    const url = spec.target_url;
    var cfg = cli.Config{
        .connections = concurrency,
        .duration_s = spec.duration_s,
        .warmup_s = spec.warmup_s orelse 0,
        .warmup_explicit = spec.warmup_s != null,
        .streams = spec.streams,
        .rate_limit = spec.rate_limit orelse 0,
        .global_rate_limit = spec.global_rate_limit,
        .cpu_offset = spec.cpu_offset,
        .collect_worker_affinity = true,
        .raw_url = url,
        .proto = spec.protocol orelse return error.InvalidProtocol,
        .verify_tls = spec.verify_tls,
        .ca_file = if (spec.ca_file.len > 0) spec.ca_file else null,
        .allow_mldsa = spec.allow_mldsa,
        .crl_file = if (spec.crl_file.len > 0) spec.crl_file else null,
        .prefer_ipv6 = spec.prefer_ipv6,
        .dns_resolver = spec.dns_resolver orelse return error.InvalidDnsResolver,
        .distributed = spec.distributed,
        .selected_nodes = if (spec.nodes.len > 0) spec.nodes else null,
        .cancel_requested = &global_ui_state.stop_requested,
        .threads = spec.threadCount(),
    };
    errdefer cfg.deinit(allocator);

    cfg.url = try cli.ParsedUrl.parse(url);
    cfg.target_ip = cfg.url.host;
    cfg.is_ipv6 = cfg.url.is_ipv6;

    if (cli.address_mod.parseIpLiteralOnly(allocator, cfg.url.host) catch null) |res| {
        cfg.target_ip = res.ip;
        cfg.target_ip_owned = res.ip;
        if (res.family == .ipv6) cfg.is_ipv6 = true;
    } else if (!spec.distributed) {
        const res = switch (cfg.dns_resolver) {
            .posix => try cli.resolveHostDual(allocator, cfg.url.host, cfg.prefer_ipv6),
            .zlstack => try cli.resolveHostZlstackDual(allocator, cfg.url.host, cfg.prefer_ipv6),
        };
        cfg.target_ip = res.ip;
        cfg.target_ip_owned = res.ip;
        cfg.is_ipv6 = res.family == .ipv6;
    }

    if (cfg.proto == .auto) {
        if (std.mem.eql(u8, cfg.url.scheme, "ws") or std.mem.eql(u8, cfg.url.scheme, "wss")) {
            cfg.proto = .ws;
        } else if (std.mem.eql(u8, cfg.url.scheme, "grpc") or std.mem.eql(u8, cfg.url.scheme, "grpcs")) {
            cfg.proto = .grpc;
        } else if (cfg.url.is_tls) {
            cfg.proto = .h2;
        } else {
            cfg.proto = .h1;
        }
    }

    return cfg;
}

pub fn runAsyncJobWorker(allocator: std.mem.Allocator, owned_arena: std.heap.ArenaAllocator, slot: usize, spec: ParsedJobSpec) void {
    var arena = owned_arena;
    const result = runJob(allocator, slot, spec);
    arena.deinit();
    _ = finishJob(allocator, slot, result);
}

pub fn executeJob(allocator: std.mem.Allocator, slot: usize, spec: ParsedJobSpec) BenchmarkJob {
    return finishJob(allocator, slot, runJob(allocator, slot, spec));
}

fn finishJob(allocator: std.mem.Allocator, slot: usize, result: anyerror!metrics_mod.AggregatedMetrics) BenchmarkJob {
    global_ui_state.lock.lock();
    defer global_ui_state.lock.unlock();
    const job = &global_ui_state.jobs[slot];
    const stop_requested = global_ui_state.stop_requested.load(.acquire);
    if (result) |value| {
        var agg = value;
        if (agg.per_node) |nodes| {
            job.endpoint_json = std.json.Stringify.valueAlloc(std.heap.page_allocator, nodes, .{}) catch null;
        } else if (agg.worker_cpu_ids != null) {
            const local: metrics_mod.PerNodeMetric = .{
                .host = "local",
                .bind_ip = "",
                .conns = agg.concurrency,
                .success = agg.valid and !agg.aborted and !stop_requested,
                .qps = agg.qps,
                .p99_ms = latencyMs(agg.latency.percentile(99)),
                .duration_s = agg.duration_s,
                .target_rate_qps = agg.target_rate_qps,
                .drain_duration_s = agg.drain_duration_s,
                .requests_sent = agg.requests_sent,
                .requests_completed = agg.requests_completed,
                .requests_failed = agg.requests_failed,
                .requests_aborted_at_stop = agg.requests_aborted_at_stop,
                .requests_drained_completed = agg.requests_drained_completed,
                .requests_drained_failed = agg.requests_drained_failed,
                .requests_drained_non_2xx = agg.requests_drained_non_2xx,
                .status_2xx = agg.status_2xx,
                .errors_connect = agg.errors_connect,
                .errors_timeout = agg.errors_timeout,
                .errors_read_write = agg.errors_read_write,
                .client_samples = agg.client_samples,
                .client_softnet_drops = if (agg.client_samples > 0) agg.client_softnet_drops else null,
                .client_cpu_pct_peak = agg.client_cpu_pct_peak,
                .client_saturation = agg.client_saturation,
                .generator = agg.generator,
                .worker_cpu_ids = agg.worker_cpu_ids,
                .error_msg = if (agg.valid and !stop_requested) null else if (stop_requested) "cancelled" else agg.validity_reason,
            };
            job.endpoint_json = std.json.Stringify.valueAlloc(std.heap.page_allocator, &[_]metrics_mod.PerNodeMetric{local}, .{}) catch null;
        }
        agg.freeReportDetails(allocator);
        agg.aborted = agg.aborted or stop_requested;
        if (!agg.aborted and global_ui_state.live_clock_out_of_budget) {
            agg.valid = false;
            agg.validity_reason = "generator_clock_skew";
        }
        applyJobResult(job, agg);
    } else |err| {
        const cancelled = err == error.Canceled or stop_requested;
        job.status = if (cancelled) .CANCELLED else .FAILED;
        job.sample_valid = false;
        _ = putFixedField(&job.reason_buf, &job.reason_len, if (cancelled) "cancelled" else @errorName(err));
    }
    if (global_ui_state.soak) |*tracker| {
        const verdict = tracker.finish(if (job.status == .COMPLETED) job.duration_s else null);
        job.overall_sla_pass = job.sla_pass;
        job.soak_verdict = verdict;
        job.sla_pass = job.sla_pass and verdict == .PASS;
        job.soak_json = tracker.toJson(std.heap.page_allocator) catch null;
        tracker.deinit(std.heap.page_allocator);
        global_ui_state.soak = null;
    }
    persistJobLocked(job);
    global_ui_state.running = false;
    return job.*;
}

fn publishSample(ctx: *anyopaque, sample: runner.ProgressSample) void {
    const monitor: *saturation.Monitor = @ptrCast(@alignCast(ctx));
    monitor.observe(sample.saturationSample());
    global_ui_state.lock.lock();
    defer global_ui_state.lock.unlock();
    global_ui_state.live_sample = sample;
    if (global_ui_state.soak) |*tracker| {
        tracker.observe(std.heap.page_allocator, 0, "local", "", .{
            .t_s = sample.elapsed_s,
            .interval_s = sample.interval_s,
            .qps = 0,
            .errors = 0,
            .bytes = 0,
            .p99_ms = 0,
            .outcomes = sample.outcomes,
            .requests = sample.delta_requests,
            .window_start_ns = sample.window_start_ns,
            .window_end_ns = sample.window_end_ns,
            .rss_kb = if (sample.rss_kb > 0) sample.rss_kb else null,
            .fds = if (sample.fds > 0) sample.fds else null,
        }) catch {
            tracker.noteObservationFailure();
        };
    }
}

fn publishPhase(_: *anyopaque, phase: runner.Phase) void {
    global_ui_state.lock.lock();
    defer global_ui_state.lock.unlock();
    global_ui_state.live_phase = phase;
}

fn publishEndpoint(_: *anyopaque, update: cluster.LiveEndpoint) void {
    const state = &global_ui_state;
    state.lock.lock();
    defer state.lock.unlock();
    if (state.soak) |*tracker| {
        tracker.observe(std.heap.page_allocator, update.index, update.host, update.bind_ip, update.sample) catch {
            tracker.noteObservationFailure();
        };
        if (update.sample_loss) |loss| tracker.noteSampleLoss(update.index, loss);
    }
    var entry = update;
    if (entry.sample != null) entry.sample_received_ns = time.nanoTimestamp();
    // Latch a confirmed skew even if the pair returns within budget later.
    defer state.live_clock_out_of_budget = state.live_clock_out_of_budget or
        live_aggregate.clockOutOfBudget(state.live_endpoints.items);
    for (state.live_endpoints.items) |*current| {
        if (current.index != entry.index) continue;
        entry.previous_sample = current.previous_sample;
        entry.previous_sample_received_ns = current.previous_sample_received_ns;
        if (current.sample) |previous| {
            if (entry.sample == null or entry.sample.?.t_s == previous.t_s) {
                entry.sample = previous;
                entry.sample_received_ns = current.sample_received_ns;
            } else {
                entry.previous_sample = previous;
                entry.previous_sample_received_ns = current.sample_received_ns;
            }
        }
        current.* = entry;
        return;
    }
    state.live_endpoints.append(std.heap.page_allocator, entry) catch return;
}

fn runJob(allocator: std.mem.Allocator, slot: usize, spec: ParsedJobSpec) !metrics_mod.AggregatedMetrics {
    var cfg = try prepareConfig(allocator, spec);
    defer cfg.deinit(allocator);
    global_ui_state.lock.lock();
    const job = &global_ui_state.jobs[slot];
    _ = putFixedField(&job.protocol_buf, &job.protocol_len, @tagName(cfg.proto));
    global_ui_state.lock.unlock();
    if (!spec.distributed) {
        var monitor = saturation.Monitor.init(cfg.proto != .h3);
        var result = try runner.runEngineWithHook(allocator, cfg, true, .{
            .ctx = &monitor,
            .interval_s = 1,
            .on_sample = publishSample,
            .on_phase = publishPhase,
        });
        monitor.applyTo(&result);
        return result;
    }
    const zl_cfg = http_util.g_zl_cfg orelse return error.NoClusterConfiguration;
    return cluster.runDistributedObserved(allocator, zl_cfg.*, cfg, true, true, .{
        .ctx = &global_ui_state,
        .publish = publishEndpoint,
        .backfill_agent_samples = spec.soak_settings != null,
    });
}

fn applyJobResult(job: *BenchmarkJob, agg: metrics_mod.AggregatedMetrics) void {
    const has_samples = agg.latency.count > 0;
    job.p50_ms = if (has_samples) latencyMs(agg.latency.percentile(50.0)) else 0;
    job.p90_ms = if (has_samples) latencyMs(agg.latency.percentile(90.0)) else 0;
    job.p99_ms = if (has_samples) latencyMs(agg.latency.percentile(99.0)) else 0;
    const non_success = agg.requests_completed -| agg.status_2xx;
    job.errors = non_success + agg.requests_failed + agg.requests_aborted_at_stop +
        agg.requests_drained_failed + agg.requests_drained_non_2xx;
    job.total_requests = agg.requests_sent;
    job.error_rate_pct = if (job.total_requests > 0)
        @as(f64, @floatFromInt(job.errors)) * 100.0 / @as(f64, @floatFromInt(job.total_requests))
    else
        0;
    job.sample_valid = agg.valid and !agg.aborted;
    _ = putFixedField(&job.reason_buf, &job.reason_len, if (agg.aborted) "cancelled" else agg.validity_reason);
    job.status = if (agg.aborted) .CANCELLED else .COMPLETED;
    job.sla_pass = job.sample_valid.? and agg.requests_completed > 0 and
        agg.qps >= job.min_qps and job.p99_ms <= job.max_p99_ms and job.error_rate_pct <= job.max_error_rate;
    job.qps = agg.qps;
    job.mb_s = agg.throughput_mb_s;
    job.elapsed_s = agg.duration_s;
    job.last_agg = agg;
    if (job.status == .CANCELLED) {
        job.last_agg.?.valid = false;
        job.last_agg.?.validity_reason = "cancelled";
    }
}

fn latencyMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

pub const ParsedJobSpec = struct {
    project: []const u8 = "default-service",
    /// 必须由请求显式给出：空值在提交入口被拒。旧默认值是硬编码内网 IP，
    /// JSON 解析失败时会静默拿它去打流（评审 P3-15 附带发现）。
    target_url: []const u8 = "",
    scenario: []const u8 = "blast",
    protocol: ?cli.Protocol = .auto,
    dns_resolver: ?cli.DnsResolver = .posix,
    verify_tls: bool = false,
    /// HTTP/3 自定义 CA（PEM）；空字符串表示不指定。
    ca_file: []const u8 = "",
    /// HTTP/3 实验性 ML-DSA-65 证书校验。
    allow_mldsa: bool = false,
    /// HTTP/3 ML-DSA CRL 文件；空字符串表示不指定。
    crl_file: []const u8 = "",
    prefer_ipv6: bool = false,
    concurrency: usize = 1000,
    thread_count: ?usize = null,
    duration_s: f64 = 10.0,
    warmup_s: ?f64 = null,
    streams: usize = 1,
    rate_limit: ?u32 = null,
    global_rate_limit: ?u32 = null,
    cpu_offset: usize = 0,
    max_p99_ms: f64 = 25.0,
    min_qps: f64 = 100.0,
    max_error_rate: f64 = 0.5,
    distributed: bool = false,
    sut_id: ?[]const u8 = null,
    invalid_options: bool = false,
    nodes: []const []const u8 = &.{}, // 主机或发压端点 ID
    soak_settings: ?soak_report.Settings = null,

    pub fn threadCount(self: ParsedJobSpec) usize {
        return self.thread_count orelse @max(1, @min(self.concurrency, std.Thread.getCpuCount() catch 4));
    }
};

pub const SavedRun = struct {
    version: u8 = 1,
    spec: ParsedJobSpec,
    transport: enum { local, agent, ssh },
    agent_port: ?u16 = null,
    ssh_bind_ip: ?[]const u8 = null,
    controller_sha256: ?[]const u8 = null,
};

/// 从 HTTP body 提取 JSON 对象文本（容忍前后 header/换行），用于 std.json 解析
/// 从 HTTP body 提取 JSON 对象文本（容忍前后 header/换行），用于 std.json 解析
pub fn extractJsonObject(body: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, body, '{') orelse return null;
    const end = std.mem.lastIndexOfScalar(u8, body, '}') orelse return null;
    if (end <= start) return null;
    return body[start .. end + 1];
}

pub fn jsonStr(obj: std.json.ObjectMap, a: std.mem.Allocator, keys: []const []const u8, dflt: []const u8) []const u8 {
    for (keys) |k| {
        if (obj.get(k)) |v| if (v == .string and v.string.len > 0) {
            return a.dupe(u8, v.string) catch dflt;
        };
    }
    return dflt;
}

pub fn jsonNum(obj: std.json.ObjectMap, key: []const u8, dflt: f64) f64 {
    const v = obj.get(key) orelse return dflt;
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch std.math.nan(f64),
        else => std.math.nan(f64),
    };
}

/// 基于 std.json 的稳健解析（旧实现用 indexOf 手工切分，转义/嵌套/字段顺序稍变即错位）。
/// 字符串结果复制到 allocator（调用方用 arena 统一管理生命周期），杜绝悬垂与越界。
/// 基于 std.json 的稳健解析（旧实现用 indexOf 手工切分，转义/嵌套/字段顺序稍变即错位）。
/// 字符串结果复制到 allocator（调用方用 arena 统一管理生命周期），杜绝悬垂与越界。
pub fn parseJobSpecFromHttp(allocator: std.mem.Allocator, req: []const u8) ParsedJobSpec {
    var spec = ParsedJobSpec{};
    const body_idx = std.mem.indexOf(u8, req, "\r\n\r\n") orelse return spec;
    const body = req[body_idx + 4 ..];
    const json_text = extractJsonObject(body) orelse return spec;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_text, .{}) catch return spec;
    defer parsed.deinit();
    if (parsed.value != .object) return spec;
    const obj = parsed.value.object;

    spec.project = jsonStr(obj, allocator, &.{"project"}, spec.project);
    spec.target_url = jsonStr(obj, allocator, &.{ "target_url", "url" }, spec.target_url);
    spec.ca_file = jsonStr(obj, allocator, &.{"ca_file"}, spec.ca_file);
    spec.crl_file = jsonStr(obj, allocator, &.{"crl_file"}, spec.crl_file);
    if (obj.get("scenario")) |value| {
        if (value != .string) {
            spec.invalid_options = true;
            return spec;
        }
        spec.scenario = allocator.dupe(u8, value.string) catch {
            spec.invalid_options = true;
            return spec;
        };
    }
    if (obj.get("protocol") orelse obj.get("proto")) |value|
        spec.protocol = if (value == .string) cli.Protocol.parse(value.string) else null;
    if (obj.get("dns_resolver")) |value|
        spec.dns_resolver = if (value == .string) std.meta.stringToEnum(cli.DnsResolver, value.string) else null;
    const conc = jsonNum(obj, "concurrency", jsonNum(obj, "connections", @floatFromInt(spec.concurrency)));
    spec.concurrency = if (conc >= 1 and conc < @as(f64, @floatFromInt(@as(u128, 1) << @bitSizeOf(usize))) and @floor(conc) == conc) @intFromFloat(conc) else 0;
    spec.duration_s = jsonNum(obj, "duration_s", spec.duration_s);
    if (obj.get("warmup_s")) |value| {
        switch (value) {
            .null => {},
            .integer => spec.warmup_s = @floatFromInt(value.integer),
            .float => spec.warmup_s = value.float,
            else => spec.invalid_options = true,
        }
    }
    inline for (.{ "streams", "rate_limit", "global_rate_limit", "cpu_offset", "thread_count" }) |name| {
        if (obj.get(name)) |value| {
            const T = @FieldType(ParsedJobSpec, name);
            const optional = @typeInfo(T) == .optional;
            const Int = if (optional) @typeInfo(T).optional.child else T;
            if (!(optional and value == .null)) {
                if (value != .integer or value.integer < 0 or value.integer > std.math.maxInt(Int)) {
                    spec.invalid_options = true;
                } else {
                    @field(spec, name) = @as(Int, @intCast(value.integer));
                }
            }
        }
    }
    spec.max_p99_ms = jsonNum(obj, "max_p99_ms", jsonNum(obj, "sla_p99_ms", spec.max_p99_ms));
    spec.min_qps = jsonNum(obj, "min_qps", spec.min_qps);
    spec.max_error_rate = jsonNum(obj, "max_error_rate", spec.max_error_rate);

    inline for (.{ "distributed", "verify_tls", "allow_mldsa", "prefer_ipv6" }) |name| {
        if (obj.get(name)) |value| {
            if (value != .bool) {
                spec.invalid_options = true;
                return spec;
            }
            @field(spec, name) = value.bool;
        }
    }

    if (obj.get("sut_id")) |value| {
        if (value == .string) {
            const id = std.mem.trim(u8, value.string, " \t\r\n");
            spec.sut_id = if (id.len == 0) null else allocator.dupe(u8, id) catch {
                spec.invalid_options = true;
                return spec;
            };
        } else if (value != .null) {
            spec.invalid_options = true;
        }
    }
    if (obj.get("nodes")) |value| {
        spec.nodes = readNodeSelection(allocator, value) catch {
            spec.invalid_options = true;
            return spec;
        };
    }
    if (std.mem.eql(u8, spec.scenario, "soak")) {
        const config = if (http_util.g_zl_cfg) |cfg| cfg.soak else http_util.config_mod.SoakConfig{};
        spec.soak_settings = .{
            .interval_s = @max(1, config.interval_s),
            .min_qps = spec.min_qps,
            .endpoint_min_qps = config.endpoint_min_qps,
            .max_error_rate = spec.max_error_rate,
            .max_rss_growth_pct = @max(0, config.max_rss_growth_pct),
        };
    }

    return spec;
}

fn readNodeSelection(allocator: std.mem.Allocator, value: std.json.Value) ![]const []const u8 {
    if (value != .array) return error.InvalidNodes;
    const nodes = try allocator.alloc([]const u8, value.array.items.len);
    for (value.array.items, nodes) |item, *node| {
        if (item != .string or item.string.len == 0) return error.InvalidNodes;
        node.* = try allocator.dupe(u8, item.string);
    }
    return nodes;
}

test "jobs: restoreJobHistory merges event lines per job and marks interrupted runs failed" {
    var pb: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, "/tmp/zlbench-ui-jobs-{d}.jsonl", .{time.nanoTimestamp()});
    const path_z = std.fmt.allocPrintSentinel(std.testing.allocator, "{s}", .{path}, 0) catch return;
    defer std.testing.allocator.free(path_z);
    defer _ = c.unlink(path_z.ptr);
    // jobStorePath() 缓存解析结果，测试里必须一起复位
    const old_len = g_store_path_len;
    g_store_path_len = 0;
    if (c.setenv("ZLBENCH_JOB_STORE", path_z.ptr, 1) != 0) return error.SetEnvFailed;
    defer _ = c.unsetenv("ZLBENCH_JOB_STORE");

    job_store.append(path, .{ .job_id = "job-1500", .project = "p", .target_url = "http://a/", .scenario = "blast", .status = .RUNNING });
    job_store.append(path, .{ .job_id = "job-1501", .project = "p", .target_url = "http://b/", .scenario = "blast", .status = .COMPLETED, .qps = 900 });
    job_store.append(path, .{ .job_id = "job-1500", .project = "p", .target_url = "http://a/", .scenario = "blast", .status = .COMPLETED, .qps = 1000, .sla_pass = true });

    const old_count = jobs.global_ui_state.job_count;
    const old_next = jobs.global_ui_state.next_id;
    const old_slot = jobs.global_ui_state.next_slot;
    defer {
        jobs.global_ui_state.job_count = old_count;
        jobs.global_ui_state.next_id = old_next;
        jobs.global_ui_state.next_slot = old_slot;
        g_store_path_len = old_len;
    }
    jobs.global_ui_state.job_count = 0;
    jobs.global_ui_state.next_slot = 0;

    const n = restoreJobHistory(std.testing.allocator);
    // 3 行事件 → 2 个任务；job-1500 显示终态而不是被中断时的 RUNNING
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(usize, 2), jobs.global_ui_state.job_count);
    try std.testing.expectEqual(JobStatus.COMPLETED, jobs.global_ui_state.jobs[0].status);
    try std.testing.expectEqual(@as(f64, 1000), jobs.global_ui_state.jobs[0].qps);
    try std.testing.expect(jobs.global_ui_state.jobs[0].sla_pass);
    // next_id 续接：重启后的新任务不能复用历史里出现过的 id
    try std.testing.expectEqual(@as(usize, 1502), jobs.global_ui_state.next_id);

    // 只有 RUNNING 行的任务：上一个进程已经没了，必须显示 FAILED
    jobs.global_ui_state.job_count = 0;
    _ = c.unlink(path_z.ptr);
    job_store.append(path, .{ .job_id = "job-1600", .target_url = "http://c/", .status = .RUNNING });
    try std.testing.expectEqual(@as(usize, 1), restoreJobHistory(std.testing.allocator));
    try std.testing.expectEqual(JobStatus.FAILED, jobs.global_ui_state.jobs[0].status);
}

test "jobs: putFixedField refuses oversized input instead of truncating" {
    var buf: [8]u8 = undefined;
    var len: usize = 0;
    try std.testing.expect(putFixedField(&buf, &len, "12345678")); // 恰好装满
    try std.testing.expectEqual(@as(usize, 8), len);
    len = 3;
    try std.testing.expect(!putFixedField(&buf, &len, "123456789")); // 超长必须拒绝
    try std.testing.expectEqual(@as(usize, 3), len); // 拒绝时不改动原长度
}

test "jobs: parseJobSpecFromHttp reads aliases, numbers, distributed and nodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const req = "POST /api/jobs HTTP/1.1\r\nContent-Length: 5\r\n\r\n" ++
        "{\"url\":\"http://10.0.0.1:8080/\",\"concurrency\":2000,\"duration_s\":5.5," ++
        "\"distributed\":true,\"nodes\":[\"192.168.2.31\",\"192.168.2.32\"]," ++
        "\"max_p99_ms\":30}junk-after-json";
    const spec = parseJobSpecFromHttp(a, req);
    try std.testing.expectEqualStrings("http://10.0.0.1:8080/", spec.target_url); // url 别名
    try std.testing.expectEqual(@as(usize, 2000), spec.concurrency);
    try std.testing.expectEqual(@as(f64, 5.5), spec.duration_s);
    try std.testing.expectEqual(@as(f64, 30.0), spec.max_p99_ms);
    try std.testing.expect(spec.distributed);
    try std.testing.expectEqual(@as(usize, 2), spec.nodes.len);
    try std.testing.expectEqualStrings("192.168.2.32", spec.nodes[1]);

    // 垃圾输入回落默认值而不是半解析
    const bad = parseJobSpecFromHttp(a, "POST /x HTTP/1.1\r\n\r\nnot-json");
    try std.testing.expectEqual(@as(usize, 0), bad.target_url.len); // 非法 JSON 不得回落到任何默认目标
    const nobody = parseJobSpecFromHttp(a, "GET /x HTTP/1.1\r\n\r\n");
    const default_spec: ParsedJobSpec = .{};
    try std.testing.expectEqual(default_spec.concurrency, nobody.concurrency); // 无 body=全默认
}

test "jobs: parseJobSpecFromHttp reads ca_file, allow_mldsa and crl_file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const req = "POST /api/jobs HTTP/1.1\r\n\r\n" ++
        "{\"target_url\":\"https://127.0.0.1/\",\"protocol\":\"h3\",\"verify_tls\":true," ++
        "\"ca_file\":\"/tmp/pqc.pem\",\"allow_mldsa\":true,\"crl_file\":\"/tmp/pqc.crl\"}";
    const spec = parseJobSpecFromHttp(arena.allocator(), req);
    try std.testing.expectEqualStrings("/tmp/pqc.pem", spec.ca_file);
    try std.testing.expect(spec.allow_mldsa);
    try std.testing.expect(spec.verify_tls);
    try std.testing.expectEqualStrings("/tmp/pqc.crl", spec.crl_file);
}

test "jobs: jobSpecTooLong mirrors the fixed storage sizes" {
    var spec = ParsedJobSpec{};
    try std.testing.expect(jobSpecTooLong(spec) == null);
    const proto = comptime std.mem.zeroes(BenchmarkJob);
    var big_url = std.mem.zeroes([proto.target_url_buf.len + 1]u8);
    @memset(&big_url, 'a');
    spec.target_url = &big_url;
    try std.testing.expectEqualStrings("target_url", jobSpecTooLong(spec).?);
    spec.target_url = "";
    var big_proj = std.mem.zeroes([proto.project_buf.len + 1]u8);
    @memset(&big_proj, 'p');
    spec.project = &big_proj;
    try std.testing.expectEqualStrings("project", jobSpecTooLong(spec).?);
}

test "jobs: JobStatus.asString matches the API contract" {
    try std.testing.expectEqualStrings("QUEUED", JobStatus.QUEUED.asString());
    try std.testing.expectEqualStrings("RUNNING", JobStatus.RUNNING.asString());
    try std.testing.expectEqualStrings("COMPLETED", JobStatus.COMPLETED.asString());
    try std.testing.expectEqualStrings("FAILED", JobStatus.FAILED.asString());
}

test "jobs: WebUiState ring buffer wraps cleanly" {
    var state = WebUiState{};
    try std.testing.expect(state.latestJob() == null);

    // 连续分配 35 个任务槽位（超过 MAX_JOBS=32）
    for (0..35) |i| {
        const alloc = state.allocateJobSlot();
        alloc.job.concurrency = i + 1;
        try std.testing.expectEqual(1001 + i, alloc.job_num);
        try std.testing.expectEqual(i % MAX_JOBS, alloc.slot);
        try std.testing.expectEqual(i + 1, state.latestJob().?.concurrency);
    }

    try std.testing.expectEqual(@as(usize, 32), state.job_count);
    // 35 个任务后，latestJob 必须对应第 35 个（concurrency=35, slot=2）
    try std.testing.expectEqual(@as(usize, 35), state.latestJob().?.concurrency);
}

test "jobs: failed samples cannot pass the SLA and cancelled samples retain their reason" {
    var job: BenchmarkJob = .{ .min_qps = 1 };
    const valid: metrics_mod.AggregatedMetrics = .{
        .qps = 100,
        .valid = true,
        .validity_reason = "valid",
        .requests_completed = 100,
        .requests_sent = 100,
        .status_2xx = 100,
    };
    applyJobResult(&job, valid);
    try std.testing.expect(job.sla_pass);

    var invalid = valid;
    invalid.valid = false;
    invalid.validity_reason = "non_2xx_response";
    invalid.status_2xx = 0;
    invalid.status_5xx = 100;
    applyJobResult(&job, invalid);
    try std.testing.expect(!job.sla_pass);
    try std.testing.expectEqual(@as(u64, 100), job.errors);
    try std.testing.expectEqualStrings("non_2xx_response", job.validityReason());

    invalid.aborted = true;
    applyJobResult(&job, invalid);
    try std.testing.expectEqual(JobStatus.CANCELLED, job.status);
    var restored: BenchmarkJob = .{};
    const record = recordOfJob(&job);
    try std.testing.expect(fillJobFromRecord(&restored, &record));
    try std.testing.expectEqual(JobStatus.CANCELLED, restored.status);
    try std.testing.expectEqualStrings("cancelled", restored.reportMetrics().validity_reason);
}
