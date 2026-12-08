//! Agent 任务槽生命周期：报告所有权、停止标记与停机排空。
//!
//! 从 agent.zig 拆出（按生命周期职责重构）。依赖注入 AgentState，
//! 不直接引用进程级全局，便于单测与后续多实例化。

const std = @import("std");
const time = @import("../stats/time.zig");
const sample_spool = @import("sample_spool.zig");
const agent_state = @import("agent_state.zig");
const TaskSlot = agent_state.TaskSlot;
const AgentState = agent_state.AgentState;

/// 覆盖式保存/释放上一任务报告（须持 acquire 锁）。
/// 超过 4MB 视为异常按无报告处理——诚实置空，让编排侧 fail-closed，而不是截断后硬解析。
pub fn storeReport(slot: *TaskSlot, report: []const u8) void {
    if (slot.report_buf.len > 0) {
        std.c.free(slot.report_buf.ptr);
        slot.report_buf = &.{};
    }
    if (report.len == 0 or report.len > 4 * 1024 * 1024) return;
    slot.report_buf = std.heap.c_allocator.dupe(u8, report) catch return;
}

/// Signal the task while retaining its slot until the child exits and reports.
pub fn requestStopLocked(slot: *TaskSlot) void {
    if (!slot.running) return;
    slot.stop_requested.store(true, .release);
    if (!slot.thread_alive) {
        slot.running = false;
        slot.status = .STOPPED;
    }
}

/// 停机排空结果：inflight = 收到停止标记的运行中任务数，leftover = 排空窗口耗尽
/// 后仍未收尾的槽数（进程退出会腰斩它们，日志里必须留痕，否则事后无从判断丢了几条）。
pub const ShutdownDrain = struct { inflight: usize = 0, leftover: usize = 0 };

/// 排空预算：够 engine 侧在 tick 点落终态并写完报表，又不至于拖住 systemd 停机。
const SHUTDOWN_DRAIN_BUDGET_NS: u64 = 8_000_000_000;
const SHUTDOWN_DRAIN_STEP_NS: u64 = 100_000_000;

/// SIGTERM/SIGINT 停机排空（评审 P2-11）：单元里 KillSignal=SIGTERM 后，旧行为是
/// accept 循环一 break 进程就退，在跑任务的 worker 线程被腰斩 —— 编排侧只看到连接被拒，
/// 部分报表一并丢失。这里先给每个运行中槽位打停止标记（线程在 tick 点收尾并落终态），
/// 再等一个有界窗口；超时就照常退出，绝不让停机动不动卡满 TimeoutStopSec。
pub fn drainRunningSlots(st: *AgentState) ShutdownDrain {
    st.acquire();
    var inflight: usize = 0;
    for (&st.slots) |*slot| {
        if (slot.running) {
            requestStopLocked(slot);
            inflight += 1;
        }
    }
    st.release();

    var res = ShutdownDrain{ .inflight = inflight };
    if (inflight == 0) return res;
    var waited: u64 = 0;
    while (waited < SHUTDOWN_DRAIN_BUDGET_NS) : (waited += SHUTDOWN_DRAIN_STEP_NS) {
        st.acquire();
        const busy = st.busyCountLocked();
        st.release();
        if (busy == 0) break;
        time.sleepNs(SHUTDOWN_DRAIN_STEP_NS);
    }
    st.acquire();
    res.leftover = st.busyCountLocked();
    st.release();
    return res;
}

/// 承载新任务前整体重置槽（须持锁）。复用的槽可能还挂着上一任务的报告与指标，
/// 不重置就会让编排侧读到串槽数据。
pub fn resetSlotLocked(slot: *TaskSlot, id: u64) void {
    if (slot.report_buf.len > 0) std.c.free(slot.report_buf.ptr);
    closeSample(slot);
    slot.* = .{ .id = id };
}

pub fn closeSample(slot: *TaskSlot) void {
    sample_spool.close(&slot.sample_fd);
}
