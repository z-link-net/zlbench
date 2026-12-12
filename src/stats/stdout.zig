//! stdout 机器可读输出入口：保证 JSON 完整写出。
const std = @import("std");

/// 向 stdout (fd=1) 写入完整字节串。
/// 所有 `--json` 机器可读输出必须走此函数而非 `std.debug.print`（后者写 stderr），
/// 否则 CI/CD 管道用 `2>/dev/null` 或 `>` 重定向时 JSON 会丢失。
pub fn writeStdout(bytes: []const u8) void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = std.c.write(1, bytes[written..].ptr, bytes.len - written);
        if (n <= 0) break;
        written += @intCast(n);
    }
}

/// 格式化并写入 stdout（bufPrint 级别，适合已知上限的小 JSON 片段）
pub fn printStdout(comptime fmt: []const u8, args: anytype) void {
    var buf: [16384]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    writeStdout(s);
}
