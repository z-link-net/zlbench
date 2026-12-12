//! 并行启动节点 worker，并在部分失败时取消并回收已启动线程。
//!
//! 从 cluster_worker.zig 拆出（启动/回收职责）。上下文类型保持泛型，
//! 不依赖 WorkerCtx 定义。

const std = @import("std");

pub fn startNodeWorkers(
    contexts: anytype,
    threads: anytype,
    cancel: *std.atomic.Value(bool),
    started: *usize,
    comptime spawn: fn (*@TypeOf(contexts[0])) anyerror!std.Thread,
) !void {
    errdefer {
        cancel.store(true, .release);
        for (threads[0..started.*]) |thread| thread.join();
    }
    for (contexts, threads) |*ctx, *thread| {
        thread.* = try spawn(ctx);
        started.* += 1;
    }
}
