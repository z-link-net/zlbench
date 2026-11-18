const std = @import("std");
pub const cli = @import("../cli.zig");
pub const config_mod = @import("../config/config.zig");
pub const runner = @import("../scenarios/runner.zig");
pub const cluster = @import("../orchestrator/cluster.zig");
pub const metrics_mod = @import("../stats/metrics.zig");
pub const time = @import("../stats/time.zig");
pub const security = @import("../security/guard.zig");
const job_store = @import("job_store.zig");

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

    pub fn asString(self: JobStatus) []const u8 {
        return switch (self) {
            .QUEUED => "QUEUED",
            .RUNNING => "RUNNING",
            .COMPLETED => "COMPLETED",
            .FAILED => "FAILED",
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
    stop_requested: bool = false,
    current_job_id_buf: [32]u8 = [_]u8{0} ** 32,
    current_job_id_len: usize = 0,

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
        .status = storeStatusOf(j.status),
        .sla_pass = j.sla_pass,
        .concurrency = j.concurrency,
        .duration_s = j.duration_s,
        .qps = j.qps,
        .p50_ms = j.p50_ms,
        .p90_ms = j.p90_ms,
        .p99_ms = j.p99_ms,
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
        !putFixedField(&j.scenario_buf, &j.scenario_len, r.scenario)) return false;
    j.concurrency = r.concurrency;
    j.duration_s = r.duration_s;
    j.qps = r.qps;
    j.p50_ms = r.p50_ms;
    j.p90_ms = r.p90_ms;
    j.p99_ms = r.p99_ms;
    j.errors = r.errors;
    j.total_requests = r.total_requests;
    j.elapsed_s = r.elapsed_s;
    j.created_at_s = r.created_at_s;
    j.sla_pass = r.sla_pass;
    // 上一个进程已经没了：非终态事实上就是没跑完，绝不能显示成"还在跑"
    j.status = switch (r.status) {
        .QUEUED, .RUNNING, .FAILED => .FAILED,
        .COMPLETED => .COMPLETED,
    };
    j.last_agg = null;
    return true;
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
        error.NotFound => return 0,
        else => {
            std.debug.print("WARN: 任务历史读取失败（{s}），本轮从空历史开始\n", .{@errorName(err)});
            return 0;
        },
    };
    defer job_store.freeRecords(allocator, recs);

    jobs.global_ui_state.lock.lock();
    defer jobs.global_ui_state.lock.unlock();
    // 防御：只在冷启动回放，否则会把正在跑的任务历史打乱
    if (jobs.global_ui_state.job_count != 0) return 0;

    var filled: usize = 0;
    var skipped: usize = 0;
    var max_seq: usize = 1000;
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
        if (is_new) {
            jobs.global_ui_state.job_count += 1;
            filled += 1;
        }
        if (job_store.seqOf(r.job_id)) |sq| max_seq = @max(max_seq, @as(usize, @intCast(sq)));
    }
    // id 续接：重启后新任务不能复用历史里出现过的 job_id
    if (filled > 0) {
        jobs.global_ui_state.next_id = max_seq + 1;
        jobs.global_ui_state.next_slot = filled % MAX_JOBS;
    }
    if (skipped > 0) std.debug.print("WARN: 任务历史有 {d} 条字段超长被跳过（未截断）\n", .{skipped});
    return filled;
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

pub fn prepareConfigForUrl(allocator: std.mem.Allocator, url: []const u8, concurrency: usize, duration_s: f64) !cli.Config {
    var cfg = cli.Config{
        .connections = concurrency,
        .duration_s = duration_s,
        .threads = @max(1, @min(concurrency, std.Thread.getCpuCount() catch 4)),
    };
    errdefer cfg.deinit(allocator);

    cfg.url = try cli.ParsedUrl.parse(url);
    cfg.target_ip = cfg.url.host;
    cfg.is_ipv6 = cfg.url.is_ipv6;

    if (cli.address_mod.parseIpLiteralOnly(allocator, cfg.url.host) catch null) |res| {
        cfg.target_ip = res.ip;
        cfg.target_ip_owned = res.ip;
        if (res.family == .ipv6) cfg.is_ipv6 = true;
    } else if (cfg.dns_resolver == .posix) {
        if (cli.resolveHostDual(allocator, cfg.url.host, false)) |res| {
            cfg.target_ip = res.ip;
            cfg.target_ip_owned = res.ip;
            if (res.family == .ipv6) cfg.is_ipv6 = true;
        } else |_| {}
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

pub fn runAsyncJobWorker(allocator: std.mem.Allocator, slot: usize, url: []const u8, conns: usize, dur: f64, max_p99: f64, min_qps: f64, max_err: f64, distributed: bool, nodes: ?[][]const u8) void {
    // url 是 handleAsyncJobSubmit 为本线程专门 dupe 的堆拷贝，线程负责释放
    defer allocator.free(url);
    // nodes 同理：如非空则由线程负责逐个释放后释放数组
    defer if (nodes) |owned| {
        for (owned) |n| allocator.free(n);
        allocator.free(owned);
    };

    var raw_cfg = prepareConfigForUrl(allocator, url, conns, dur) catch {
        jobs.global_ui_state.lock.lock();
        jobs.global_ui_state.running = false;
        jobs.global_ui_state.jobs[slot].status = .FAILED;
        persistJobLocked(&jobs.global_ui_state.jobs[slot]);
        jobs.global_ui_state.lock.unlock();
        return;
    };
    defer raw_cfg.deinit(allocator);

    // 分布式模式：通过 SSH 远程发压机执行；非分布式：本地引擎直打
    const agg = if (distributed) blk: {
        var zl_cfg = config_mod.ZlbenchConfig.loadDefaultOrFile(allocator, null) catch {
            jobs.global_ui_state.lock.lock();
            jobs.global_ui_state.running = false;
            jobs.global_ui_state.jobs[slot].status = .FAILED;
            persistJobLocked(&jobs.global_ui_state.jobs[slot]);
            jobs.global_ui_state.lock.unlock();
            return;
        };
        defer zl_cfg.deinit();

        // 设置 CLI 级别的节点过滤
        raw_cfg.distributed = true;
        if (nodes) |owned| {
            if (owned.len > 0) {
                raw_cfg.selected_nodes = owned;
            }
        }
        break :blk cluster.runDistributed(allocator, zl_cfg, raw_cfg, true, false) catch {
            jobs.global_ui_state.lock.lock();
            jobs.global_ui_state.running = false;
            jobs.global_ui_state.jobs[slot].status = .FAILED;
            persistJobLocked(&jobs.global_ui_state.jobs[slot]);
            jobs.global_ui_state.lock.unlock();
            return;
        };
    } else runner.runEngine(allocator, raw_cfg, true) catch {
        jobs.global_ui_state.lock.lock();
        jobs.global_ui_state.running = false;
        jobs.global_ui_state.jobs[slot].status = .FAILED;
        persistJobLocked(&jobs.global_ui_state.jobs[slot]);
        jobs.global_ui_state.lock.unlock();
        return;
    };

    const p50_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(50.0))) / 1_000_000.0 else 0.0;
    const p90_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(90.0))) / 1_000_000.0 else 0.0;
    const p99_ms = if (agg.requests_completed > 0) @as(f64, @floatFromInt(agg.latency.percentile(99.0))) / 1_000_000.0 else 0.0;
    const err_count = agg.requests_failed + agg.errors_connect + agg.errors_timeout;
    const total_reqs = agg.requests_completed + err_count;
    const error_rate_pct = if (total_reqs > 0) (@as(f64, @floatFromInt(err_count)) * 100.0) / @as(f64, @floatFromInt(total_reqs)) else 0.0;

    const sla_pass = (agg.requests_completed > 0) and
        (agg.qps >= min_qps) and
        (p99_ms <= max_p99) and
        (error_rate_pct <= max_err);

    jobs.global_ui_state.lock.lock();
    jobs.global_ui_state.running = false;
    var j = &jobs.global_ui_state.jobs[slot];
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
    j.elapsed_s = dur;
    j.last_agg = agg;
    if (j.created_at_s == 0) j.created_at_s = nowSec();
    persistJobLocked(j);
    jobs.global_ui_state.lock.unlock();
}

pub const ParsedJobSpec = struct {
    project: []const u8 = "default-service",
    /// 必须由请求显式给出：空值在提交入口被拒。旧默认值是硬编码内网 IP，
    /// JSON 解析失败时会静默拿它去打流（评审 P3-15 附带发现）。
    target_url: []const u8 = "",
    scenario: []const u8 = "blast",
    concurrency: usize = 1000,
    duration_s: f64 = 10.0,
    max_p99_ms: f64 = 25.0,
    min_qps: f64 = 100.0,
    max_error_rate: f64 = 0.5,
    distributed: bool = false,
    nodes: []const []const u8 = &.{}, // 选中的节点 ssh_host IP 列表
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
        .number_string => |s| std.fmt.parseFloat(f64, s) catch dflt,
        else => dflt,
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
    spec.scenario = jsonStr(obj, allocator, &.{"scenario"}, spec.scenario);

    const conc = jsonNum(obj, "concurrency", 0);
    if (conc > 0) spec.concurrency = @intFromFloat(conc);
    spec.duration_s = jsonNum(obj, "duration_s", spec.duration_s);
    spec.max_p99_ms = jsonNum(obj, "max_p99_ms", spec.max_p99_ms);
    spec.min_qps = jsonNum(obj, "min_qps", spec.min_qps);
    spec.max_error_rate = jsonNum(obj, "max_error_rate", spec.max_error_rate);

    // 解析 distributed 标志
    if (obj.get("distributed")) |v| {
        if (v == .bool) spec.distributed = v.bool;
    }

    // 解析 nodes 数组（节点 ssh_host IP 列表）
    if (obj.get("nodes")) |v| {
        if (v == .array) {
            var node_list: std.ArrayListUnmanaged([]const u8) = .empty;
            for (v.array.items) |item| {
                if (item == .string and item.string.len > 0) {
                    const dup = allocator.dupe(u8, item.string) catch continue;
                    node_list.append(allocator, dup) catch {
                        allocator.free(dup);
                        break;
                    };
                }
            }
            if (node_list.items.len > 0) {
                spec.nodes = node_list.toOwnedSlice(allocator) catch &.{};
            }
        }
    }

    return spec;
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
