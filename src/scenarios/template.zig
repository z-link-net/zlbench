//! 场景模板辅助：UUID 生成与变量替换。
const std = @import("std");
const time = @import("../stats/time.zig");
const swallowed = @import("../swallowed.zig");

pub const c = @cImport({
    @cInclude("openssl/rand.h");
});

/// 生成符合 RFC 4122 v4 标准的 UUID 字符串 (例如 550e8400-e29b-41d4-a716-446655440000)
pub fn generateUuidV4(out: *[36]u8) void {
    var b: [16]u8 = undefined;
    if (c.RAND_bytes(&b, 16) != 1) {
        var seed = time.nanoTimestamp();
        for (&b) |*byte| {
            seed = seed *% 6364136223846793005 +% 1;
            byte.* = @as(u8, @truncate(seed >> 32));
        }
    }

    // 设置 UUID v4 版本位与变体位
    b[6] = (b[6] & 0x0F) | 0x40; // Version 4
    b[8] = (b[8] & 0x3F) | 0x80; // Variant 1 (RFC 4122)

    _ = std.fmt.bufPrint(out, "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{
        b[0],  b[1],  b[2],  b[3],
        b[4],  b[5],  b[6],  b[7],
        b[8],  b[9],  b[10], b[11],
        b[12], b[13], b[14], b[15],
    }) catch { swallowed.note(.template_render); };
}

pub const VariableContext = struct {
    keys: [16][32]u8 = [_][32]u8{[_]u8{0} ** 32} ** 16,
    key_lens: [16]usize = [_]usize{0} ** 16,
    values: [16][128]u8 = [_][128]u8{[_]u8{0} ** 128} ** 16,
    val_lens: [16]usize = [_]usize{0} ** 16,
    count: usize = 0,
    counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),

    pub fn set(self: *VariableContext, key: []const u8, val: []const u8) void {
        for (0..self.count) |i| {
            if (std.mem.eql(u8, self.keys[i][0..self.key_lens[i]], key)) {
                const copy_len = @min(val.len, 128);
                @memcpy(self.values[i][0..copy_len], val[0..copy_len]);
                self.val_lens[i] = copy_len;
                return;
            }
        }
        if (self.count < 16) {
            const idx = self.count;
            const k_len = @min(key.len, 32);
            @memcpy(self.keys[idx][0..k_len], key[0..k_len]);
            self.key_lens[idx] = k_len;
            const v_len = @min(val.len, 128);
            @memcpy(self.values[idx][0..v_len], val[0..v_len]);
            self.val_lens[idx] = v_len;
            self.count += 1;
        }
    }

    pub fn get(self: *const VariableContext, key: []const u8) ?[]const u8 {
        for (0..self.count) |i| {
            if (std.mem.eql(u8, self.keys[i][0..self.key_lens[i]], key)) {
                return self.values[i][0..self.val_lens[i]];
            }
        }
        return null;
    }
};

/// 动态占位符模板渲染引擎 (支持 {{uuid()}}, {{timestamp_ms()}}, {{counter()}}, {{var.<key>}})
pub fn interpolateTemplate(ctx: *VariableContext, template: []const u8, out: []u8) !usize {
    var out_idx: usize = 0;
    var i: usize = 0;

    while (i < template.len) {
        if (i + 4 <= template.len and std.mem.eql(u8, template[i .. i + 2], "{{")) {
            if (std.mem.indexOf(u8, template[i..], "}}")) |close_idx| {
                const expr = template[i + 2 .. i + close_idx];
                const end_tag = i + close_idx + 2;

                if (std.mem.eql(u8, expr, "uuid()")) {
                    var uuid_buf: [36]u8 = undefined;
                    generateUuidV4(&uuid_buf);
                    if (out_idx + 36 > out.len) return error.BufferOverflow;
                    @memcpy(out[out_idx .. out_idx + 36], &uuid_buf);
                    out_idx += 36;
                } else if (std.mem.eql(u8, expr, "timestamp_ms()")) {
                    const ms = time.nanoTimestamp() / 1_000_000;
                    var ms_buf: [32]u8 = undefined;
                    const ms_str = try std.fmt.bufPrint(&ms_buf, "{d}", .{ms});
                    if (out_idx + ms_str.len > out.len) return error.BufferOverflow;
                    @memcpy(out[out_idx .. out_idx + ms_str.len], ms_str);
                    out_idx += ms_str.len;
                } else if (std.mem.eql(u8, expr, "counter()")) {
                    const c_val = ctx.counter.fetchAdd(1, .monotonic);
                    var c_buf: [32]u8 = undefined;
                    const c_str = try std.fmt.bufPrint(&c_buf, "{d}", .{c_val});
                    if (out_idx + c_str.len > out.len) return error.BufferOverflow;
                    @memcpy(out[out_idx .. out_idx + c_str.len], c_str);
                    out_idx += c_str.len;
                } else if (std.mem.startsWith(u8, expr, "var.")) {
                    const key = expr["var.".len..];
                    if (ctx.get(key)) |val| {
                        if (out_idx + val.len > out.len) return error.BufferOverflow;
                        @memcpy(out[out_idx .. out_idx + val.len], val);
                        out_idx += val.len;
                    } else {
                        // fail-closed：未定义变量不再静默产出空串，显式暴露配置错误
                        return error.UndefinedTemplateVariable;
                    }
                } else {
                    // fail-closed：未知占位符表达式不再被吞掉，显式报错
                    return error.UnknownTemplateExpression;
                }
                i = end_tag;
                continue;
            }
        }

        if (out_idx >= out.len) return error.BufferOverflow;
        out[out_idx] = template[i];
        out_idx += 1;
        i += 1;
    }

    return out_idx;
}

test "template: Template dynamic variable interpolation" {
    var ctx = VariableContext{};
    ctx.set("auth_token", "secret_jwt_xyz789");
    ctx.set("user_id", "u_4096");

    const template = "User {{var.user_id}} with token {{var.auth_token}} at seq {{counter()}}";
    var out: [256]u8 = undefined;

    const len = try interpolateTemplate(&ctx, template, &out);
    const result = out[0..len];

    try std.testing.expect(std.mem.indexOf(u8, result, "u_4096") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "secret_jwt_xyz789") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "seq 1") != null);
}

test "template: UUID v4 generation format" {
    var uuid: [36]u8 = undefined;
    generateUuidV4(&uuid);
    try std.testing.expectEqual(@as(usize, 36), uuid.len);
    try std.testing.expectEqual(@as(u8, '-'), uuid[8]);
    try std.testing.expectEqual(@as(u8, '-'), uuid[13]);
    try std.testing.expectEqual(@as(u8, '-'), uuid[18]);
    try std.testing.expectEqual(@as(u8, '-'), uuid[23]);
    try std.testing.expectEqual(@as(u8, '4'), uuid[14]); // Version 4
}
