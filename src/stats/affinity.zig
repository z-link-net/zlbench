//! CPU 亲和性：读取与统计 sched_getaffinity 掩码。
const std = @import("std");
const linux = std.os.linux;
const Mask = linux.cpu_set_t;
const bits_per_word = @bitSizeOf(usize);

pub fn current() ?Mask {
    var mask: Mask = undefined;
    const rc = linux.sched_getaffinity(0, @sizeOf(Mask), &mask);
    return if (linux.errno(rc) == .SUCCESS) mask else null;
}

pub fn count(mask: *const Mask) usize {
    var total: usize = 0;
    for (mask) |word| total += @popCount(word);
    return total;
}

pub fn availableCount() ?usize {
    const mask = current() orelse return null;
    const total = count(&mask);
    return if (total > 0) total else null;
}

pub fn selectCpu(mask: *const Mask, worker_id: usize, offset: usize) ?u16 {
    const total = count(mask);
    if (total == 0) return null;
    var ordinal = (worker_id % total + offset % total) % total;
    for (mask, 0..) |word, i| {
        const set_bits = @popCount(word);
        if (ordinal >= set_bits) {
            ordinal -= set_bits;
            continue;
        }
        var remaining = word;
        for (0..ordinal) |_| remaining &= remaining - 1;
        return @intCast(i * bits_per_word + @ctz(remaining));
    }
    return null;
}

pub fn singleCpuMask(cpu: u16) Mask {
    var mask = std.mem.zeroes(Mask);
    mask[cpu / bits_per_word] = @as(usize, 1) << @truncate(cpu % bits_per_word);
    return mask;
}

test "affinity: worker offsets select set bits across words and wrap" {
    const a = singleCpuMask(4);
    const b = singleCpuMask(6);
    const c = singleCpuMask(72);
    var mask: Mask = undefined;
    for (&mask, a, b, c) |*word, x, y, z| word.* = x | y | z;
    try std.testing.expectEqual(@as(usize, 3), count(&mask));
    try std.testing.expectEqual(@as(?u16, 4), selectCpu(&mask, 0, 0));
    try std.testing.expectEqual(@as(?u16, 72), selectCpu(&mask, 1, 1));
    try std.testing.expectEqual(@as(?u16, 4), selectCpu(&mask, 2, 1));
    try std.testing.expectEqual(@as(?u16, 4), selectCpu(&mask, std.math.maxInt(usize), 0));
    try std.testing.expectEqual(@as(?u16, null), selectCpu(&std.mem.zeroes(Mask), 0, 0));
}
