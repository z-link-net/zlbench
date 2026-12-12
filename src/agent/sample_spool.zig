//! Agent 任务采样 spool：匿名临时文件 + 增量读取。
//!
//! 从 agent.zig 拆出（按资源/生命周期重构）。spool 只承载子进程写入的 JSONL
//! 采样行；这里负责创建（创建后立即 unlink，避免退出后残留）、按游标分页读取
//! 与读取末尾最新一行。

const std = @import("std");
const os_paths = @import("../os_paths.zig");
const timeseries = @import("../report/timeseries.zig");

const c = @cImport({
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("stdlib.h");
});

extern "c" fn mkostemp(template: [*:0]u8, flags: c_int) c_int;

/// 打开一个匿名（已 unlink）的采样 spool。失败返回 null，调用方据此标记
/// `SampleLoss.spool_unavailable`，不得把"没采到"伪装成"零采样"。
pub fn open() ?c_int {
    var path = os_paths.tmp_agent_sample_template.*;
    const fd = mkostemp(&path, c.O_CLOEXEC);
    if (fd < 0) return null;
    if (c.unlink(&path) != 0) {
        _ = c.close(fd);
        return null;
    }
    return fd;
}

/// 关闭并清空槽内的 spool fd。
pub fn close(fd_ptr: *?c_int) void {
    if (fd_ptr.*) |fd| _ = c.close(fd);
    fd_ptr.* = null;
}

/// 按游标读取一段完整 JSONL 行，返回 `{"next_cursor":..,"more":..,"items":[..]}`。
/// 末尾不完整行不返回，游标只推进到最后一个换行，避免消费方解析半行。
pub fn readPage(allocator: std.mem.Allocator, fd: c_int, cursor: u64) !?[]u8 {
    const end = c.lseek(fd, 0, c.SEEK_END);
    if (end < 0 or cursor > @as(u64, @intCast(end))) return null;
    var bytes: [4 * timeseries.max_histogram_row_bytes]u8 = undefined;
    const wanted = @min(bytes.len, @as(usize, @intCast(@as(u64, @intCast(end)) - cursor)));
    const read = c.pread(fd, &bytes, wanted, @intCast(cursor));
    if (read < 0) return null;
    const count: usize = @intCast(read);
    const complete = if (std.mem.lastIndexOfScalar(u8, bytes[0..count], '\n')) |last| last + 1 else 0;
    if (complete == 0 and count == bytes.len) return null;
    const next = cursor + complete;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "{{\"next_cursor\":{d},\"more\":{any},\"items\":[", .{ next, complete > 0 and count == bytes.len and next < @as(u64, @intCast(end)) });
    var lines = std.mem.splitScalar(u8, bytes[0..complete], '\n');
    var first = true;
    while (lines.next()) |line| {
        if (line.len < 2 or line[0] != '{' or line[line.len - 1] != '}') continue;
        if (!first) try out.append(allocator, ',');
        try out.appendSlice(allocator, line);
        first = false;
    }
    try out.appendSlice(allocator, "]}");
    return try out.toOwnedSlice(allocator);
}

/// 读取 spool 末尾最后一条完整 JSONL 行。缓冲不足跨越两行时返回 null，
/// 而不是截断出一段非法 JSON。
pub fn latest(fd: c_int, buf: []u8) ?[]const u8 {
    const end = c.lseek(fd, 0, c.SEEK_END);
    if (end <= 0) return null;
    const start = @max(0, end - @as(c_long, @intCast(buf.len)));
    const count = c.pread(fd, buf.ptr, buf.len, start);
    if (count <= 0) return null;
    const bytes = buf[0..@intCast(count)];
    const last = std.mem.lastIndexOfScalar(u8, bytes, '\n') orelse return null;
    const prev = std.mem.lastIndexOfScalar(u8, bytes[0..last], '\n');
    if (prev == null and start != 0) return null;
    const line = bytes[if (prev) |n| n + 1 else 0..last];
    if (line.len < 2 or line[0] != '{' or line[line.len - 1] != '}') return null;
    return line;
}
