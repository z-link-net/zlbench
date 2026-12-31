//! WebUI HTTP 工具：静态文件映射、鉴权与请求辅助。
const std = @import("std");
pub const static = @import("static.zig");
pub const config_mod = @import("../config/config.zig");
pub const time = @import("../stats/time.zig");
pub const security = @import("../security/guard.zig");

const c = @cImport({
    @cInclude("sys/types.h");
    @cInclude("errno.h");
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("arpa/inet.h");
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("stdlib.h");
    @cInclude("sys/time.h");
});

/// 基于 Linux futex 的 Mutex：锁竞争时线程睡眠而非自旋，高并发 API 请求下避免 CPU 空转浪费。
/// 比纯自旋锁在大规模并发下节能且吞吐稳定；临界区很短时首次仍走快速 cmpxchg 无争用路径。
const http_util = @import("http_util.zig");
/// 并发闸门：限制同时处理的客户端连接数，防止恶意/误操作耗尽 fd/线程资源。
/// max 可通过环境变量 ZLBENCH_MAX_CONCURRENT 覆盖（默认 64）。
pub const DEFAULT_MAX_CONCURRENT: u32 = 64;
pub const ConnGate = struct {
    active: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    max: u32 = DEFAULT_MAX_CONCURRENT,
};
pub var g_conn_gate = ConnGate{};

/// JSON 字符串转义：将双引号、反斜杠、控制字符转义为 JSON 安全序列。
/// 防止用户输入（project/target_url 等）破坏 JSON 结构或注入恶意 JSON。
/// JSON 字符串转义：将双引号、反斜杠、控制字符转义为 JSON 安全序列。
/// 防止用户输入（project/target_url 等）破坏 JSON 结构或注入恶意 JSON。
pub fn escapeJsonString(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0...8, 11...12, 14...31 => {
                var hex_buf: [8]u8 = undefined;
                const hex = std.fmt.bufPrint(&hex_buf, "\\u{x:0>4}", .{ch}) catch "\\u0000";
                try out.appendSlice(allocator, hex);
            },
            else => try out.append(allocator, ch),
        }
    }
    return out.toOwnedSlice(allocator);
}

/// 全局 ZlbenchConfig 引用：WebUI 启动时从 main.zig 传入，用于获取集群节点列表。
/// 生命周期与进程一致，不需要释放。
/// 全局 ZlbenchConfig 引用：WebUI 启动时从 main.zig 传入，用于获取集群节点列表。
/// 生命周期与进程一致，不需要释放。
pub var g_zl_cfg: ?*const config_mod.ZlbenchConfig = null;

/// CI/CD API 鉴权令牌（来自环境变量 ZLBENCH_API_TOKEN）。
/// 为空表示未启用鉴权 —— 启动时会显著告警，REST API 完全开放，仅限可信内网/本地开发。
/// CI/CD API 鉴权令牌（来自环境变量 ZLBENCH_API_TOKEN）。
/// 为空表示未启用鉴权 —— 启动时会显著告警，REST API 完全开放，仅限可信内网/本地开发。
pub var g_api_token: []const u8 = "";
pub var g_bind_host: []const u8 = "";

pub fn loadApiToken() []const u8 {
    // libc getenv：进程环境字符串，生命周期与进程一致，无需复制
    const raw = c.getenv("ZLBENCH_API_TOKEN") orelse return "";
    return std.mem.span(raw);
}

/// WebUI 静态资源目录路径（环境变量 ZLBENCH_WEBUI_DIR 可覆盖）。
/// 优先从该目录读取 index.html 及其他静态文件；
/// 读取失败时回退到编译时嵌入版本（static.INDEX_HTML）。
/// 这样修改前端页面后无需重新编译，直接替换文件即可生效。
/// WebUI 静态资源目录路径（环境变量 ZLBENCH_WEBUI_DIR 可覆盖）。
/// 优先从该目录读取 index.html 及其他静态文件；
/// 读取失败时回退到编译时嵌入版本（static.INDEX_HTML）。
/// 这样修改前端页面后无需重新编译，直接替换文件即可生效。
pub const DEFAULT_WEBUI_DIR = "src/webui/assets";

pub var g_webui_dir: []const u8 = DEFAULT_WEBUI_DIR;

/// 尝试从文件系统读取 WebUI 页面 HTML。
/// 查找顺序：
///   1. 环境变量 ZLBENCH_WEBUI_DIR 指定的目录下的 index.html
///   2. 默认目录 src/webui/assets/index.html
///   3. 回退到编译时嵌入的 static.INDEX_HTML
/// 尝试从文件系统读取 WebUI 页面 HTML。
/// 查找顺序：
///   1. 环境变量 ZLBENCH_WEBUI_DIR 指定的目录下的 index.html
///   2. 默认目录 src/webui/assets/index.html
///   3. 回退到编译时嵌入的 static.INDEX_HTML
pub fn loadHtmlFromAssets(allocator: std.mem.Allocator) []const u8 {
    // 首次调用时从环境变量加载自定义目录
    if (std.mem.eql(u8, http_util.g_webui_dir, DEFAULT_WEBUI_DIR)) {
        if (c.getenv("ZLBENCH_WEBUI_DIR")) |env_dir| {
            const dir = std.mem.span(env_dir);
            if (dir.len > 0) http_util.g_webui_dir = dir;
        }
    }

    // 尝试读取 <http_util.g_webui_dir>/index.html
    // Zig 0.16 文件 IO 需要显式 std.Io 实例
    const io = std.Io.Threaded.global_single_threaded.io();
    var path_buf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/index.html", .{http_util.g_webui_dir}) catch return static.INDEX_HTML;
    const buf = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(2_000_000)) catch return static.INDEX_HTML;
    if (buf.len == 0) {
        allocator.free(buf);
        return static.INDEX_HTML;
    }
    return buf;
}

/// 尝试从文件系统读取静态资源文件（CSS/JS/图片等）。
/// 路径映射：/assets/style.css → <http_util.g_webui_dir>/style.css
/// 返回文件内容，找不到时返回 null。
/// 尝试从文件系统读取静态资源文件（CSS/JS/图片等）。
/// 路径映射：/assets/style.css → <http_util.g_webui_dir>/style.css
/// 返回文件内容，找不到时返回 null。
pub fn loadStaticAsset(allocator: std.mem.Allocator, url_path: []const u8) ?[]const u8 {
    // 安全检查：防止路径穿越攻击
    if (std.mem.indexOf(u8, url_path, "..") != null) return null;

    // 同时兼容 /assets/styles.css（标准）与 /styles.css、/js/app.js（页面相对引用）。
    const rel_path = if (std.mem.startsWith(u8, url_path, "/assets/"))
        url_path["/assets/".len..]
    else if (std.mem.startsWith(u8, url_path, "/"))
        url_path[1..]
    else
        return null;
    if (rel_path.len == 0 or !isStaticAssetPath(rel_path)) return null;

    // Zig 0.16 文件 IO 需要显式 std.Io 实例
    const io = std.Io.Threaded.global_single_threaded.io();
    var path_buf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ http_util.g_webui_dir, rel_path }) catch return embeddedAsset(allocator, url_path);
    // 文件缺失时回退到编译期嵌入资源（独立二进制部署没有 assets 目录）。
    const buf = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(2_000_000)) catch return embeddedAsset(allocator, url_path);
    if (buf.len == 0) {
        allocator.free(buf);
        return embeddedAsset(allocator, url_path);
    }
    return buf;
}

/// 只放行前端静态资源扩展名，避免把 WebUI 目录里的配置/源码当静态文件送出。
fn isStaticAssetPath(rel_path: []const u8) bool {
    const extensions = [_][]const u8{ ".css", ".js", ".svg", ".png", ".jpg", ".jpeg", ".ico", ".webp", ".woff2" };
    for (extensions) |ext| {
        if (std.mem.endsWith(u8, rel_path, ext)) return true;
    }
    return false;
}

/// 复制一份嵌入资源，保证调用方可以无差别 free（与文件读取路径一致）。
fn embeddedAsset(allocator: std.mem.Allocator, url_path: []const u8) ?[]const u8 {
    const body = static.assetForPath(url_path) orelse return null;
    return allocator.dupe(u8, body) catch null;
}

/// 根据文件扩展名返回 Content-Type
/// 根据文件扩展名返回 Content-Type
pub fn contentTypeForPath(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".html") or std.mem.endsWith(u8, path, ".htm")) return "text/html; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".css")) return "text/css; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".js")) return "application/javascript; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".json")) return "application/json; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".svg")) return "image/svg+xml";
    if (std.mem.endsWith(u8, path, ".png")) return "image/png";
    if (std.mem.endsWith(u8, path, ".jpg") or std.mem.endsWith(u8, path, ".jpeg")) return "image/jpeg";
    if (std.mem.endsWith(u8, path, ".ico")) return "image/x-icon";
    return "application/octet-stream";
}

/// 从 HTTP 请求中提取指定头部值（大小写不敏感）
/// 从 HTTP 请求中提取指定头部值（大小写不敏感）
pub const httpHeader = @import("../proto/http_request.zig").header;

/// 鉴权判定：未配置 token 时放行（启动已告警）；配置后要求
/// Authorization: Bearer <token> 或 X-API-Token: <token> 精确匹配
/// 鉴权判定：未配置 token 时放行（启动已告警）；配置后要求
/// Authorization: Bearer <token> 或 X-API-Token: <token> 精确匹配
pub fn authorized(req: []const u8) bool {
    if (http_util.g_api_token.len == 0) return true;
    const raw = httpHeader(req, "authorization") orelse httpHeader(req, "x-api-token") orelse return false;
    var tok = raw;
    if (std.ascii.startsWithIgnoreCase(raw, "Bearer ")) tok = raw[7..];
    return security.tokenEquals(http_util.g_api_token, std.mem.trim(u8, tok, " "));
}

pub fn requiresAuthForGet(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "/api/") or
        std.mem.eql(u8, path, "/metrics") or
        std.mem.eql(u8, path, "/ws/realtime");
}

fn hostWithoutPort(host_header: []const u8) []const u8 {
    if (host_header.len == 0) return host_header;
    if (host_header[0] == '[') {
        if (std.mem.indexOfScalar(u8, host_header, ']')) |end| return host_header[0 .. end + 1];
        return host_header;
    }
    if (std.mem.indexOfScalar(u8, host_header, ':')) |idx| return host_header[0..idx];
    return host_header;
}

pub fn requestHostAllowed(req: []const u8) bool {
    const host_header = httpHeader(req, "host") orelse return false;
    const host_only = hostWithoutPort(host_header);
    if (host_only.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(host_only, "localhost")) return true;
    var ip_raw = host_only;
    if (ip_raw[0] == '[' and std.mem.endsWith(u8, ip_raw, "]")) ip_raw = ip_raw[1 .. ip_raw.len - 1];
    var zbuf: [64]u8 = undefined;
    if (ip_raw.len < zbuf.len) {
        @memcpy(zbuf[0..ip_raw.len], ip_raw);
        zbuf[ip_raw.len] = 0;
        var a4: c.in_addr = undefined;
        if (c.inet_pton(c.AF_INET, &zbuf, &a4) == 1) return true;
        var a6: c.in6_addr = undefined;
        if (c.inet_pton(c.AF_INET6, &zbuf, &a6) == 1) return true;
    }
    if (g_bind_host.len > 0 and
        !security.isWildcardBind(g_bind_host) and
        std.ascii.eqlIgnoreCase(host_only, g_bind_host))
    {
        return true;
    }
    return false;
}

pub fn sameOriginAllowed(req: []const u8) bool {
    const origin = httpHeader(req, "origin") orelse return true;
    if (std.ascii.eqlIgnoreCase(origin, "null")) return false;
    const rest = if (std.ascii.startsWithIgnoreCase(origin, "http://"))
        origin[7..]
    else if (std.ascii.startsWithIgnoreCase(origin, "https://"))
        origin[8..]
    else
        return false;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const origin_host = rest[0..slash];
    const host_header = httpHeader(req, "host") orelse return false;
    return std.ascii.eqlIgnoreCase(origin_host, std.mem.trim(u8, host_header, " "));
}

pub fn requiresJsonContentType(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "/api/start") or
        std.mem.startsWith(u8, path, "/api/v1/benchmark") or
        std.mem.startsWith(u8, path, "/api/benchmark") or
        std.mem.eql(u8, path, "/api/v1/jobs") or
        std.mem.eql(u8, path, "/api/jobs") or
        std.mem.eql(u8, path, "/api/v1/jobs/import") or
        std.mem.eql(u8, path, "/api/jobs/import") or
        std.mem.eql(u8, path, "/api/cluster/preflight");
}

pub fn jsonContentTypeAllowed(req: []const u8) bool {
    const ct = httpHeader(req, "content-type") orelse return false;
    const semi = std.mem.indexOfScalar(u8, ct, ';') orelse ct.len;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, ct[0..semi], " "), "application/json");
}

pub fn sendHtmlResponse(fd: c_int, content: []const u8, is_head: bool) !void {
    var header_buf: [256]u8 = undefined;
    const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{content.len});
    try sendResponseBytes(fd, header);
    if (!is_head) try sendResponseBytes(fd, content);
}

/// 发送静态文件响应（支持任意 Content-Type，用于 CSS/JS/图片等）
/// 发送静态文件响应（支持任意 Content-Type，用于 CSS/JS/图片等）
pub fn sendStaticFileResponse(fd: c_int, content: []const u8, content_type: []const u8, is_head: bool) !void {
    var header_buf: [256]u8 = undefined;
    const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\nCache-Control: no-cache\r\n\r\n", .{ content_type, content.len });
    _ = c.send(fd, header.ptr, header.len, 0);
    if (!is_head) {
        _ = c.send(fd, content.ptr, content.len, 0);
    }
}

pub fn sendJsonResponse(fd: c_int, status_code: u16, json_content: []const u8) !void {
    var header_buf: [256]u8 = undefined;
    const status_text = switch (status_code) {
        200 => "OK",
        201 => "Created",
        401 => "Unauthorized",
        404 => "Not Found",
        409 => "Conflict",
        412 => "Precondition Failed",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        else => "Bad Request",
    };
    const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 {d} {s}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status_code, status_text, json_content.len });
    try sendResponseBytes(fd, header);
    try sendResponseBytes(fd, json_content);
}

pub fn sendResponseBytes(fd: c_int, bytes: []const u8) !void {
    var remaining = bytes;
    while (remaining.len != 0) {
        const sent = c.send(fd, remaining.ptr, remaining.len, c.MSG_NOSIGNAL);
        if (sent < 0 and std.c._errno().* == c.EINTR) continue;
        if (sent <= 0) return error.SendFailed;
        remaining = remaining[@intCast(sent)..];
    }
}

pub fn sendNotFound(fd: c_int) !void {
    const not_found = "HTTP/1.1 404 Not Found\r\nContent-Length: 13\r\nConnection: close\r\n\r\n404 Not Found";
    _ = c.send(fd, not_found.ptr, not_found.len, 0);
}

// 返回配置的集群节点列表 JSON，供前端渲染节点选择复选框
test "http_util: escapeJsonString escapes quotes and backslashes" {
    const allocator = std.testing.allocator;
    const escaped = try escapeJsonString(allocator, "hello\"world\\test");
    defer allocator.free(escaped);
    try std.testing.expectEqualStrings("hello\\\"world\\\\test", escaped);
}

test "http_util: escapeJsonString escapes control characters" {
    const allocator = std.testing.allocator;
    const escaped = try escapeJsonString(allocator, "a\nb\rc\td");
    defer allocator.free(escaped);
    try std.testing.expectEqualStrings("a\\nb\\rc\\td", escaped);
}

test "http_util: escapeJsonString passes through normal text" {
    const allocator = std.testing.allocator;
    const escaped = try escapeJsonString(allocator, "normal text 123");
    defer allocator.free(escaped);
    try std.testing.expectEqualStrings("normal text 123", escaped);
}

test "http_util: httpHeader is case-insensitive and never matches the request line" {
    const req = "GET /api/status HTTP/1.1\r\nHost: 127.0.0.1\r\nCoNtEnT-lEnGtH:  42 \r\nX-Empty:\r\n\r\n";
    try std.testing.expectEqualStrings("127.0.0.1", httpHeader(req, "host").?);
    try std.testing.expectEqualStrings("42", httpHeader(req, "content-length").?);
    try std.testing.expectEqualStrings("", httpHeader(req, "x-empty").?);
    try std.testing.expect(httpHeader(req, "authorization") == null);
    // request line 里的 "GET /api/status" 含冒号吗？不含——但带端口的 URL 会让 naive 解析错位
    const req2 = "POST http://host:8080/x HTTP/1.1\r\nA: b\r\n\r\n";
    try std.testing.expect(httpHeader(req2, "http") == null);
    try std.testing.expectEqualStrings("b", httpHeader(req2, "a").?);
}

test "http_util: authorized enforces token only when configured" {
    const saved = http_util.g_api_token;
    defer http_util.g_api_token = saved;

    http_util.g_api_token = "";
    try std.testing.expect(authorized("GET /x HTTP/1.1\r\n\r\n")); // 无令牌=放行（启动已告警）

    http_util.g_api_token = "s3cret";
    try std.testing.expect(authorized("POST /api/jobs HTTP/1.1\r\nAuthorization: Bearer s3cret\r\n\r\n"));
    try std.testing.expect(authorized("POST /api/jobs HTTP/1.1\r\nX-API-Token: s3cret\r\n\r\n"));
    try std.testing.expect(!authorized("POST /api/jobs HTTP/1.1\r\nAuthorization: Bearer wrong\r\n\r\n"));
    try std.testing.expect(!authorized("POST /api/jobs HTTP/1.1\r\n\r\n"));
}

test "http_util: requiresAuthForGet covers API, metrics and websocket only" {
    try std.testing.expect(http_util.requiresAuthForGet("/api/status"));
    try std.testing.expect(http_util.requiresAuthForGet("/api/export"));
    try std.testing.expect(http_util.requiresAuthForGet("/api/v1/jobs/job-1/summary.md"));
    try std.testing.expect(http_util.requiresAuthForGet("/metrics"));
    try std.testing.expect(http_util.requiresAuthForGet("/ws/realtime"));
    try std.testing.expect(!http_util.requiresAuthForGet("/"));
    try std.testing.expect(!http_util.requiresAuthForGet("/assets/app.js"));
}

test "http_util: static asset routing blocks traversal and maps content types" {
    try std.testing.expectEqualStrings("text/css; charset=utf-8", contentTypeForPath("a/b.css"));
    try std.testing.expectEqualStrings("application/octet-stream", contentTypeForPath("mystery"));
    // 路径穿越与非法前缀必须在读文件之前就被拒（不接触文件系统）
    try std.testing.expect(loadStaticAsset(std.testing.allocator, "/assets/../../etc/passwd") == null);
    try std.testing.expect(loadStaticAsset(std.testing.allocator, "/etc/passwd") == null);
    try std.testing.expect(loadStaticAsset(std.testing.allocator, "/assets/") == null);
}

test "http_util: Host/Origin/Content-Type guards reject cross-site and rebinding requests" {
    const same_host = "POST /api/start HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nOrigin: http://127.0.0.1:8080\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}";
    try std.testing.expect(http_util.requestHostAllowed(same_host));
    try std.testing.expect(http_util.sameOriginAllowed(same_host));
    try std.testing.expect(http_util.jsonContentTypeAllowed(same_host));
    try std.testing.expect(http_util.requiresJsonContentType("/api/start"));

    const localhost_req = "GET /api/status HTTP/1.1\r\nHost: localhost:8080\r\n\r\n";
    try std.testing.expect(http_util.requestHostAllowed(localhost_req));
    const ipv6_req = "GET /api/status HTTP/1.1\r\nHost: [::1]:8080\r\n\r\n";
    try std.testing.expect(http_util.requestHostAllowed(ipv6_req));
    const rebinding = "GET /api/export HTTP/1.1\r\nHost: evil.example:8080\r\n\r\n";
    try std.testing.expect(!http_util.requestHostAllowed(rebinding));
    const cross_origin = "POST /api/start HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nOrigin: http://evil.example\r\nContent-Type: text/plain\r\n\r\n{}";
    try std.testing.expect(!http_util.sameOriginAllowed(cross_origin));
    try std.testing.expect(!http_util.jsonContentTypeAllowed(cross_origin));
    const null_origin = "POST /api/start HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nOrigin: null\r\n\r\n";
    try std.testing.expect(!http_util.sameOriginAllowed(null_origin));
}
