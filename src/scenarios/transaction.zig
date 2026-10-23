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

/// 简单的零分配 JSON 字段提取器 (从 JSON 响应体中抽取字符串值)
pub fn extractJsonString(json: []const u8, field: []const u8, out: []u8) ?[]const u8 {
    var search_buf: [64]u8 = undefined;
    const pattern = std.fmt.bufPrint(&search_buf, "\"{s}\":\"", .{field}) catch return null;
    if (std.mem.indexOf(u8, json, pattern)) |idx| {
        const start = idx + pattern.len;
        if (std.mem.indexOfScalar(u8, json[start..], '"')) |end_idx| {
            const val = json[start .. start + end_idx];
            if (val.len > out.len) return null;
            @memcpy(out[0..val.len], val);
            return out[0..val.len];
        }
    }
    return null;
}

test "JSON field extraction" {
    const json = "{\"status\":\"ok\",\"token\":\"jwt_auth_token_9999\",\"uid\":10086}";
    var out: [64]u8 = undefined;
    const token = extractJsonString(json, "token", &out);
    try std.testing.expect(token != null);
    try std.testing.expectEqualStrings("jwt_auth_token_9999", token.?);
}

test "Multi-step transaction chaining simulation" {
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
