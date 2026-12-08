//! Agent 任务槽与全局状态的类型定义。
//!
//! 从 agent.zig 拆出（按资源/生命周期职责重构）。这里只定义状态与锁内操作，
//! 不包含 HTTP RPC、spool 或任务执行逻辑。

const std = @import("std");
const timeseries = @import("../report/timeseries.zig");

pub const AgentTaskStatus = enum {
    IDLE,
    SCHEDULED,
    RUNNING,
    COMPLETED,
    FAILED,
    STOPPED,
};

/// 单进程任务槽上限（评审 P2-10：agent 并发任务数可配）。
/// 再往上瓶颈已在 CPU / 网卡队列而不是槽位，16 足够覆盖一机多 IP 多队列的发压场景。
pub const MAX_TASK_SLOTS: usize = 16;

/// 一个任务槽 = 一次 dispatch 的全部可变状态。
/// 旧实现把这些字段平铺在 AgentState 上，等价于"永远只有 1 个槽"：
/// 第二个任务只能吃 429，且停止标志是全局 bool，停 A 会连带杀掉 B。
pub const TaskSlot = struct {
    /// 任务 id（0 表示槽从未使用）；task/stop 与 status 用 ?task=<id> 定位
    id: u64 = 0,
    status: AgentTaskStatus = .IDLE,
    running: bool = false,
    t0_timestamp_ns: u64 = 0,
    concurrency: usize = 0,
    duration_s: f64 = 0,
    qps: f64 = 0.0,
    /// 本任务的完整 run JSON 报告（含 latency_buckets / latency_stats）。
    /// 只回传 p50/p99 会让编排侧退化到"4 点重建分布"，分位必然失真。
    /// 堆 dupe、无固定上限（评审 P1-4：旧 16KB 静态缓冲静默截断大报告，
    /// 编排侧拿到残缺 JSON 整场误判 FAIL）。所有权归 c_allocator，
    /// 覆盖/重置时释放；一律在 agent 锁保护下读写。
    report_buf: []u8 = &.{},
    sample_fd: ?c_int = null,
    sample_release_ns: u64 = 0,
    sample_loss: ?timeseries.SampleLoss = null,
    p50_ms: f64 = 0.0,
    p99_ms: f64 = 0.0,
    errors: u64 = 0,
    /// 本槽停止哨兵（由 T0 等待和子进程执行检查）。
    /// 必须按槽独立，否则全局标志会让"停一个"变成"停全部"。
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// 线程收尾并写完报告之前禁止复用槽。
    thread_alive: bool = false,
};

pub const AgentState = struct {
    port: u16 = 9091,
    // P3-16: Agent 鉴权 Token
    api_token: ?[]const u8 = null,
    /// 允许同时承载的任务数（评审 P2-10）。1 = 旧单任务语义：第二个 dispatch
    /// 直接 429，且无 id 轮询看到的仍是同一个槽，编排侧行为完全不变。
    max_tasks: usize = 1,
    sample_max_bytes: usize = 64 * 1024 * 1024,
    sample_ttl_ns: u64 = 3600 * std.time.ns_per_s,
    slots: [MAX_TASK_SLOTS]TaskSlot = std.mem.zeroes([MAX_TASK_SLOTS]TaskSlot),
    /// 最近一次分配/读取的槽下标：不带 task id 的 status 轮询读它，
    /// 保持无任务 ID 的查询兼容。
    last_slot: usize = 0,
    next_id: u64 = 1,
    lock: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn acquire(self: *AgentState) void {
        while (self.lock.swap(true, .acquire)) {
            std.atomic.spinLoopHint();
        }
    }
    pub fn release(self: *AgentState) void {
        self.lock.store(false, .release);
    }

    /// 持锁调用：占用中的槽数（运行中，或终态已标但线程尚未收尾）
    pub fn busyCountLocked(self: *AgentState) usize {
        var n: usize = 0;
        for (&self.slots) |*s| {
            if (s.running or s.thread_alive) n += 1;
        }
        return n;
    }

    /// 持锁调用：分配一个可用槽并返回下标；已达 max_tasks 返回 null。
    /// 优先从未使用（id==0）的槽，全用完时复用最旧的终态槽。
    pub fn allocSlotLocked(self: *AgentState) ?usize {
        if (self.busyCountLocked() >= self.max_tasks) return null;
        for (&self.slots, 0..) |*s, idx| {
            if (s.id == 0 and !s.running and !s.thread_alive) {
                self.last_slot = idx;
                return idx;
            }
        }
        var best: ?usize = null;
        for (&self.slots, 0..) |*s, idx| {
            if (s.running or s.thread_alive) continue;
            if (best == null or s.id < self.slots[best.?].id) best = idx;
        }
        if (best) |b| self.last_slot = b;
        return best;
    }

    /// 持锁调用：按 task id 定位槽（id==0 是"从未使用"，不参与匹配）
    pub fn findSlotLocked(self: *AgentState, id: u64) ?*TaskSlot {
        if (id == 0) return null;
        for (&self.slots) |*s| {
            if (s.id == id) return s;
        }
        return null;
    }

    /// 持锁调用：无 task id 查询时的默认槽（等价旧单槽语义）
    pub fn primarySlotLocked(self: *AgentState) *TaskSlot {
        return &self.slots[self.last_slot];
    }
};
