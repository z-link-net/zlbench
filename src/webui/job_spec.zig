//! Web UI 任务规格与提交请求解析。
//!
//! 从 jobs.zig 拆出（任务状态机与 HTTP 查询解耦）。这里只负责把请求体转成
//! ParsedJobSpec；任务生命周期、执行与持久化仍归 jobs.zig。

const std = @import("std");
const cli = @import("../cli.zig");
const soak_report = @import("soak_report.zig");
const http_util = @import("http_util.zig");

pub const ParsedJobSpec = struct {
    project: []const u8 = "default-service",
    /// 必须由请求显式给出：空值在提交入口被拒。旧默认值是硬编码内网 IP，
    /// JSON 解析失败时会静默拿它去打流（评审 P3-15 附带发现）。
    target_url: []const u8 = "",
    scenario: []const u8 = "blast",
    protocol: ?cli.Protocol = .auto,
    dns_resolver: ?cli.DnsResolver = .posix,
    verify_tls: bool = false,
    /// HTTP/3 自定义 CA（PEM）；空字符串表示不指定。
    ca_file: []const u8 = "",
    /// HTTP/3 实验性 ML-DSA-65 证书校验。
    allow_mldsa: bool = false,
    /// HTTP/3 ML-DSA CRL 文件；空字符串表示不指定。
    crl_file: []const u8 = "",
    prefer_ipv6: bool = false,
    concurrency: usize = 1000,
    thread_count: ?usize = null,
    duration_s: f64 = 10.0,
    warmup_s: ?f64 = null,
    streams: usize = 1,
    rate_limit: ?u32 = null,
    global_rate_limit: ?u32 = null,
    cpu_offset: usize = 0,
    max_p99_ms: f64 = 25.0,
    min_qps: f64 = 100.0,
    max_error_rate: f64 = 0.5,
    distributed: bool = false,
    sut_id: ?[]const u8 = null,
    invalid_options: bool = false,
    nodes: []const []const u8 = &.{}, // 主机或发压端点 ID
    soak_settings: ?soak_report.Settings = null,

    pub fn threadCount(self: ParsedJobSpec) usize {
        return self.thread_count orelse @max(1, @min(self.concurrency, std.Thread.getCpuCount() catch 4));
    }
};

/// 从 HTTP body 提取 JSON 对象文本（容忍前后 header/换行），用于 std.json 解析
/// 从 HTTP body 提取 JSON 对象文本（容忍前后 header/换行），用于 std.json 解析
pub fn extractJsonObject(body: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, body, '{') orelse return null;
    const end = std.mem.lastIndexOfScalar(u8, body, '}') orelse return null;
    if (end <= start) return null;
    return body[start .. end + 1];
}

pub fn jsonStr(obj: std.json.ObjectMap, a: std.mem.Allocator, keys: []const []const u8, dflt: []const u8) []const u8 {
    for (keys) |k| {
        if (obj.get(k)) |v| if (v == .string and v.string.len > 0) {
            return a.dupe(u8, v.string) catch dflt;
        };
    }
    return dflt;
}

pub fn jsonNum(obj: std.json.ObjectMap, key: []const u8, dflt: f64) f64 {
    const v = obj.get(key) orelse return dflt;
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch std.math.nan(f64),
        else => std.math.nan(f64),
    };
}

/// 基于 std.json 的稳健解析（旧实现用 indexOf 手工切分，转义/嵌套/字段顺序稍变即错位）。
/// 字符串结果复制到 allocator（调用方用 arena 统一管理生命周期），杜绝悬垂与越界。
/// 基于 std.json 的稳健解析（旧实现用 indexOf 手工切分，转义/嵌套/字段顺序稍变即错位）。
/// 字符串结果复制到 allocator（调用方用 arena 统一管理生命周期），杜绝悬垂与越界。
pub fn parseJobSpecFromHttp(allocator: std.mem.Allocator, req: []const u8) ParsedJobSpec {
    var spec = ParsedJobSpec{};
    const body_idx = std.mem.indexOf(u8, req, "\r\n\r\n") orelse return spec;
    const body = req[body_idx + 4 ..];
    const json_text = extractJsonObject(body) orelse return spec;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_text, .{}) catch return spec;
    defer parsed.deinit();
    if (parsed.value != .object) return spec;
    const obj = parsed.value.object;

    spec.project = jsonStr(obj, allocator, &.{"project"}, spec.project);
    spec.target_url = jsonStr(obj, allocator, &.{ "target_url", "url" }, spec.target_url);
    spec.ca_file = jsonStr(obj, allocator, &.{"ca_file"}, spec.ca_file);
    spec.crl_file = jsonStr(obj, allocator, &.{"crl_file"}, spec.crl_file);
    if (obj.get("scenario")) |value| {
        if (value != .string) {
            spec.invalid_options = true;
            return spec;
        }
        spec.scenario = allocator.dupe(u8, value.string) catch {
            spec.invalid_options = true;
            return spec;
        };
    }
    if (obj.get("protocol") orelse obj.get("proto")) |value|
        spec.protocol = if (value == .string) cli.Protocol.parse(value.string) else null;
    if (obj.get("dns_resolver")) |value|
        spec.dns_resolver = if (value == .string) std.meta.stringToEnum(cli.DnsResolver, value.string) else null;
    const conc = jsonNum(obj, "concurrency", jsonNum(obj, "connections", @floatFromInt(spec.concurrency)));
    spec.concurrency = if (conc >= 1 and conc < @as(f64, @floatFromInt(@as(u128, 1) << @bitSizeOf(usize))) and @floor(conc) == conc) @intFromFloat(conc) else 0;
    spec.duration_s = jsonNum(obj, "duration_s", spec.duration_s);
    if (obj.get("warmup_s")) |value| {
        switch (value) {
            .null => {},
            .integer => spec.warmup_s = @floatFromInt(value.integer),
            .float => spec.warmup_s = value.float,
            else => spec.invalid_options = true,
        }
    }
    inline for (.{ "streams", "rate_limit", "global_rate_limit", "cpu_offset", "thread_count" }) |name| {
        if (obj.get(name)) |value| {
            const T = @FieldType(ParsedJobSpec, name);
            const optional = @typeInfo(T) == .optional;
            const Int = if (optional) @typeInfo(T).optional.child else T;
            if (!(optional and value == .null)) {
                if (value != .integer or value.integer < 0 or value.integer > std.math.maxInt(Int)) {
                    spec.invalid_options = true;
                } else {
                    @field(spec, name) = @as(Int, @intCast(value.integer));
                }
            }
        }
    }
    spec.max_p99_ms = jsonNum(obj, "max_p99_ms", jsonNum(obj, "sla_p99_ms", spec.max_p99_ms));
    spec.min_qps = jsonNum(obj, "min_qps", spec.min_qps);
    spec.max_error_rate = jsonNum(obj, "max_error_rate", spec.max_error_rate);

    inline for (.{ "distributed", "verify_tls", "allow_mldsa", "prefer_ipv6" }) |name| {
        if (obj.get(name)) |value| {
            if (value != .bool) {
                spec.invalid_options = true;
                return spec;
            }
            @field(spec, name) = value.bool;
        }
    }

    if (obj.get("sut_id")) |value| {
        if (value == .string) {
            const id = std.mem.trim(u8, value.string, " \t\r\n");
            spec.sut_id = if (id.len == 0) null else allocator.dupe(u8, id) catch {
                spec.invalid_options = true;
                return spec;
            };
        } else if (value != .null) {
            spec.invalid_options = true;
        }
    }
    if (obj.get("nodes")) |value| {
        spec.nodes = readNodeSelection(allocator, value) catch {
            spec.invalid_options = true;
            return spec;
        };
    }
    if (std.mem.eql(u8, spec.scenario, "soak")) {
        const config = if (http_util.g_zl_cfg) |cfg| cfg.soak else http_util.config_mod.SoakConfig{};
        spec.soak_settings = .{
            .interval_s = @max(1, config.interval_s),
            .min_qps = spec.min_qps,
            .endpoint_min_qps = config.endpoint_min_qps,
            .max_error_rate = spec.max_error_rate,
            .max_rss_growth_pct = @max(0, config.max_rss_growth_pct),
        };
    }

    return spec;
}

fn readNodeSelection(allocator: std.mem.Allocator, value: std.json.Value) ![]const []const u8 {
    if (value != .array) return error.InvalidNodes;
    const nodes = try allocator.alloc([]const u8, value.array.items.len);
    for (value.array.items, nodes) |item, *node| {
        if (item != .string or item.string.len == 0) return error.InvalidNodes;
        node.* = try allocator.dupe(u8, item.string);
    }
    return nodes;
}
