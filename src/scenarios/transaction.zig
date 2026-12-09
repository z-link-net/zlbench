//! 事务场景：多步骤请求编排与响应值提取。
const std = @import("std");
const tmpl = @import("template.zig");
const time = @import("../stats/time.zig");
const metrics_mod = @import("../stats/metrics.zig");

pub const TransactionStep = struct {
    name: []const u8,
    method: []const u8 = "GET",
    path: []const u8,
    headers: []const u8 = "",
    body: []const u8 = "",
    extract_key: ?[]const u8 = null,
    extract_json_field: ?[]const u8 = null,
};

pub const TransactionMetrics = struct {
    completed_txs: u64 = 0,
    failed_txs: u64 = 0,
    total_time_ns: u64 = 0,
    step_latencies_ns: [8]u64 = [_]u64{0} ** 8,
    step_counts: [8]u64 = [_]u64{0} ** 8,
    step_errors: [8]u64 = [_]u64{0} ** 8,
};

/// JSON 字符串字段提取器（稳健版）：容忍 `:` 两侧空白，并解码常见转义序列。
/// 旧实现对 `"field":"` 做无空格字面匹配，标准格式化（带缩进/空格）或含转义的
/// 值会静默失配，导致下游模板变量为空而无任何报错。
pub fn extractJsonString(json: []const u8, field: []const u8, out: []u8) ?[]const u8 {
    var search_buf: [128]u8 = undefined;
    // 只定位到键与冒号（"field":），随后跳过空白再要求起始双引号
    const key_pat = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{field}) catch return null;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, json, at, key_pat)) |idx| : (at = idx + key_pat.len) {
        var p = idx + key_pat.len;
        while (p < json.len and (json[p] == ' ' or json[p] == '\t' or json[p] == '\n' or json[p] == '\r')) : (p += 1) {}
        if (p >= json.len or json[p] != '"') continue; // 非字符串值（数字/对象）跳过
        p += 1; // 跳过起始引号
        var w: usize = 0;
        while (p < json.len) : (p += 1) {
            const ch = json[p];
            if (ch == '"') break; // 正常结束
            if (ch == '\\') {
                if (p + 1 >= json.len) return null;
                p += 1;
                const e: ?u8 = switch (json[p]) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    '"' => '"',
                    '\\' => '\\',
                    '/' => '/',
                    else => null,
                };
                const ec = e orelse json[p]; // 未知转义按原样保留（如 \u 简化处理）
                if (w >= out.len) return null;
                out[w] = ec;
                w += 1;
            } else {
                if (w >= out.len) return null;
                out[w] = ch;
                w += 1;
            }
        }
        return out[0..w];
    }
    return null;
}

test "transaction: extractJsonString tolerates whitespace and escapes" {
    // 带缩进/空格的格式化 JSON
    const pretty = "{\n  \"token\":  \"abc\",\n  \"uid\": 100\n}";
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("abc", extractJsonString(pretty, "token", &buf).?);
    // 数字字段不误提取
    try std.testing.expect(extractJsonString(pretty, "uid", &buf) == null);
    // 转义序列解码
    const esc = "{\"msg\":\"x\\\"y\\\\z\"}";
    const got = extractJsonString(esc, "msg", &buf).?;
    try std.testing.expectEqualStrings("x\"y\\z", got);
}

test "transaction: JSON field extraction" {
    const json = "{\"status\":\"ok\",\"token\":\"jwt_auth_token_9999\",\"uid\":10086}";
    var out: [64]u8 = undefined;
    const token = extractJsonString(json, "token", &out);
    try std.testing.expect(token != null);
    try std.testing.expectEqualStrings("jwt_auth_token_9999", token.?);
}

test "transaction: Multi-step transaction chaining simulation" {
    var session_ctx = tmpl.VariableContext{};

    // Step 1: 模拟登录并提取 Token
    const step1_resp = "{\"code\":200,\"token\":\"token_abc_123\",\"user_id\":\"u_77\"}";
    var token_buf: [64]u8 = undefined;
    if (extractJsonString(step1_resp, "token", &token_buf)) |tok| {
        session_ctx.set("auth_token", tok);
    }
    var uid_buf: [64]u8 = undefined;
    if (extractJsonString(step1_resp, "user_id", &uid_buf)) |uid| {
        session_ctx.set("uid", uid);
    }

    // Step 2: 模拟加购并带入 Token 与 UID
    const step2_req_template = "POST /api/v1/cart?uid={{var.uid}} HTTP/1.1\r\nAuthorization: Bearer {{var.auth_token}}\r\n\r\n";
    var step2_buf: [256]u8 = undefined;
    const step2_len = try tmpl.interpolateTemplate(&session_ctx, step2_req_template, &step2_buf);
    const step2_req = step2_buf[0..step2_len];

    try std.testing.expect(std.mem.indexOf(u8, step2_req, "uid=u_77") != null);
    try std.testing.expect(std.mem.indexOf(u8, step2_req, "Authorization: Bearer token_abc_123") != null);
}
