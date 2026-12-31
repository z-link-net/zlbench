//! WebUI 基线（baseline）管理：pin/unpin、任务快照与归档读写。
//! 从 jobs.zig 拆出（2026-12-20）：基线归档集合与在跑任务队列解耦，
//! 避免 jobs.zig 继续向千行膨胀。jobs_baseline 单向依赖 jobs，不反向回指。
const std = @import("std");
const jobs = @import("jobs.zig");
const job_store = @import("job_store.zig");

const BenchmarkJob = jobs.BenchmarkJob;

const BaselineChange = enum { pin, unpin };

pub fn loadBaselines(allocator: std.mem.Allocator) ![]job_store.Record {
    const path = try jobs.baselinePath(allocator);
    defer allocator.free(path);
    return job_store.loadBaselines(allocator, path);
}

/// 调用方拥有快照 arena。
pub fn snapshotJob(allocator: std.mem.Allocator, id: []const u8) !?BenchmarkJob {
    {
        jobs.global_ui_state.lock.lock();
        defer jobs.global_ui_state.lock.unlock();
        for (jobs.global_ui_state.jobs[0..jobs.global_ui_state.job_count]) |*job| {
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
        if (!jobs.fillJobFromRecord(&snapshot, record)) return error.InvalidBaseline;
        inline for (.{ "endpoint_json", "run_config_json", "soak_json" }) |field| {
            if (@field(record, field)) |json| @field(snapshot, field) = try allocator.dupe(u8, json);
        }
        return snapshot;
    }
    return null;
}

pub fn changeBaseline(allocator: std.mem.Allocator, id: []const u8, change: BaselineChange) !void {
    jobs.baseline_lock.lock();
    defer jobs.baseline_lock.unlock();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const path = try jobs.baselinePath(scratch);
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
        try next.append(scratch, jobs.recordOfJob(&job));
    } else if (next.items.len == records.len) {
        return;
    }
    try job_store.writeBaselines(scratch, path, next.items);
}
