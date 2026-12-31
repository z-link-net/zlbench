//! WebUI HTTP 连接分发：读取请求、鉴权、按路径调用 routes.zig 中的处理器。
// 自 routes.zig 拆分（2026-12-08）：路由处理器与连接/分发逻辑分离。
const std = @import("std");
const routes = @import("routes.zig");
const routes_jobs = @import("routes_jobs.zig");
const static = routes.static;
const http_util = @import("http_util.zig");
const jobs = @import("jobs.zig");
const jobs_baseline = @import("jobs_baseline.zig");
const http_request = @import("../proto/http_request.zig");
const swallowed = @import("../swallowed.zig");

const c = @cImport({
    @cInclude("sys/types.h");
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("arpa/inet.h");
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("stdlib.h");
    @cInclude("sys/time.h");
});

const authorized = http_util.authorized;
const requiresAuthForGet = http_util.requiresAuthForGet;
const contentTypeForPath = http_util.contentTypeForPath;
const loadHtmlFromAssets = http_util.loadHtmlFromAssets;
const loadStaticAsset = http_util.loadStaticAsset;
const sendHtmlResponse = http_util.sendHtmlResponse;
const sendJsonResponse = http_util.sendJsonResponse;
const sendNotFound = http_util.sendNotFound;
const sendStaticFileResponse = http_util.sendStaticFileResponse;

const sendStatusJson = routes.sendStatusJson;
const sendScenarioPresets = routes.sendScenarioPresets;
const sendClusterNodesJson = routes.sendClusterNodesJson;
const sendClusterPreflight = routes.sendClusterPreflight;
const sendJobListJson = routes_jobs.sendJobListJson;
const sendExportResponse = routes_jobs.sendExportResponse;
const handleJobImport = routes.handleJobImport;
const handleJobDetailRoute = routes_jobs.handleJobDetailRoute;
const handleWsRealtime = routes.handleWsRealtime;
const handleJobRerun = routes.handleJobRerun;
const handleAsyncJobSubmit = routes.handleAsyncJobSubmit;
const serveBlockingBenchmark = routes.serveBlockingBenchmark;
const requestJobStop = routes_jobs.requestJobStop;

/// 线程入口：处理完客户端后递减并发计数器
pub fn handleClientThread(allocator: std.mem.Allocator, fd: c_int) void {
    defer {
        _ = c.close(fd);
        _ = http_util.g_conn_gate.active.fetchSub(1, .release);
    }
    handleClient(allocator, fd) catch |err| {
        std.debug.print("WebUI API error: {any}\n", .{err});
    };
}

pub fn handleClient(allocator: std.mem.Allocator, fd: c_int) !void {
    // 收齐 header + Content-Length body 再解析（评审 P1-5：旧实现单次 recv 当收齐，
    // 分片送达随机 400、>8KB 的 job 提交体不可用）；超限显式 413。
    var req_buf: [32768]u8 = undefined;
    const req = http_request.readRequest(fd, &req_buf) catch |err| {
        if (err == error.TooLarge) {
            const msg = "HTTP/1.1 413 Content Too Large\r\nConnection: close\r\n\r\n";
            _ = c.send(fd, msg.ptr, msg.len, 0);
        } else if (err == error.InvalidContentLength) {
            const msg = "HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n";
            _ = c.send(fd, msg.ptr, msg.len, 0);
        }
        return;
    };

    var first_line_end: usize = 0;
    while (first_line_end < req.len and req[first_line_end] != '\r' and req[first_line_end] != '\n') : (first_line_end += 1) {}
    const first_line = req[0..first_line_end];

    var it = std.mem.splitScalar(u8, first_line, ' ');
    const method = it.next() orelse return;
    const raw_path = it.next() orelse return;
    const stop_query = "/api/stop?job_id=";

    // 路由分发
    if (std.mem.eql(u8, method, "GET") or std.mem.eql(u8, method, "HEAD")) {
        const is_head = std.mem.eql(u8, method, "HEAD");
        if (std.mem.eql(u8, raw_path, "/") or std.mem.eql(u8, raw_path, "/index.html")) {
            // 优先从文件系统读取 HTML（支持热更新），失败时回退到嵌入版本
            const html = loadHtmlFromAssets(allocator);
            defer if (html.ptr != static.INDEX_HTML.ptr) allocator.free(html);
            try sendHtmlResponse(fd, html, is_head);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/assets/") or
            std.mem.startsWith(u8, raw_path, "/js/") or
            std.mem.eql(u8, raw_path, "/styles.css"))
        {
            // 静态资源文件服务（CSS/JS/图片等），支持热更新
            if (loadStaticAsset(allocator, raw_path)) |asset| {
                defer allocator.free(asset);
                try sendStaticFileResponse(fd, asset, contentTypeForPath(raw_path), is_head);
            } else {
                try sendNotFound(fd);
            }
            return;
        }
        if (requiresAuthForGet(raw_path) and !http_util.requestHostAllowed(req)) {
            try sendJsonResponse(fd, 403, "{\"status\":\"error\",\"message\":\"forbidden host\"}");
            return;
        }
        if (requiresAuthForGet(raw_path) and !authorized(req)) {
            if (std.mem.startsWith(u8, raw_path, "/api/status")) {
                try sendJsonResponse(fd, 200, "{\"running\":false,\"stopping\":false,\"auth_required\":true,\"job_id\":\"\",\"latest_job_id\":\"\",\"live_endpoints\":[]}");
            } else {
                try sendJsonResponse(fd, 401, "{\"status\":\"error\",\"message\":\"unauthorized\"}");
            }
            return;
        }
        if (std.mem.startsWith(u8, raw_path, "/api/status")) {
            try sendStatusJson(allocator, fd);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/scenarios")) {
            try sendScenarioPresets(allocator, fd);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/cluster/nodes") or std.mem.eql(u8, raw_path, "/api/cluster")) {
            try sendClusterNodesJson(allocator, fd);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/v1/jobs/import") or std.mem.eql(u8, raw_path, "/api/jobs/import")) {
            // 导入会写入任务历史与持久化存储，必须与 POST 写端点一致做鉴权
            if (!authorized(req)) {
                try sendJsonResponse(fd, 401, "{\"status\":\"error\",\"message\":\"unauthorized\"}");
                return;
            }
            try handleJobImport(allocator, fd, req);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/v1/jobs") or std.mem.eql(u8, raw_path, "/api/jobs")) {
            // 序列化失败（如 OOM）必须回显式 500，禁止静默回 0 字节。
            sendJobListJson(allocator, fd) catch |err| {
                std.debug.print("WebUI job list error: {any}\n", .{err});
                sendJsonResponse(fd, 500, "{\"status\":\"error\",\"message\":\"job list serialization failed\"}") catch {
                    swallowed.note(.webui_send);
                };
                return;
            };
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/v1/jobs/") or std.mem.startsWith(u8, raw_path, "/api/jobs/")) {
            try handleJobDetailRoute(allocator, fd, raw_path);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/export") or std.mem.eql(u8, raw_path, "/metrics")) {
            try sendExportResponse(allocator, fd, raw_path);
            return;
        } else if (std.mem.eql(u8, raw_path, "/ws/realtime")) {
            // P2-12: WebSocket 实时推送端点
            try handleWsRealtime(allocator, fd, req);
            return;
        }
    } else if (std.mem.eql(u8, method, "POST")) {
        if (!http_util.requestHostAllowed(req) or !http_util.sameOriginAllowed(req)) {
            try sendJsonResponse(fd, 403, "{\"status\":\"error\",\"message\":\"forbidden origin\"}");
            return;
        }
        if (http_util.requiresJsonContentType(raw_path) and !http_util.jsonContentTypeAllowed(req)) {
            try sendJsonResponse(fd, 415, "{\"status\":\"error\",\"message\":\"unsupported media type\"}");
            return;
        }
        // 所有写操作端点统一鉴权
        if (!authorized(req)) {
            try sendJsonResponse(fd, 401, "{\"status\":\"error\",\"message\":\"unauthorized\"}");
            return;
        }
        if (std.mem.eql(u8, raw_path, "/api/cluster/preflight")) {
            try sendClusterPreflight(allocator, fd, req);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/v1/benchmark") or std.mem.startsWith(u8, raw_path, "/api/benchmark")) {
            try serveBlockingBenchmark(allocator, fd, req);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/v1/jobs/") and
            (std.mem.endsWith(u8, raw_path, "/pin") or std.mem.endsWith(u8, raw_path, "/unpin")))
        {
            const pin = std.mem.endsWith(u8, raw_path, "/pin");
            const suffix = if (pin) "/pin".len else "/unpin".len;
            if (raw_path.len <= "/api/v1/jobs/".len + suffix) return sendNotFound(fd);
            const id = raw_path["/api/v1/jobs/".len .. raw_path.len - suffix];
            if (id.len == 0 or std.mem.indexOfScalar(u8, id, '/') != null) return sendNotFound(fd);
            jobs_baseline.changeBaseline(allocator, id, if (pin) .pin else .unpin) catch |err| switch (err) {
                error.JobNotFound => return sendNotFound(fd),
                error.InvalidBaseline => return sendJsonResponse(fd, 409, "{\"message\":\"Only completed, valid jobs with saved evidence can be pinned\"}"),
                error.BaselineLimit => return sendJsonResponse(fd, 409, "{\"message\":\"The baseline archive is full\"}"),
                else => return sendJsonResponse(fd, 500, "{\"message\":\"Could not update the baseline archive\"}"),
            };
            try sendJsonResponse(fd, 200, if (pin) "{\"pinned\":true}" else "{\"pinned\":false}");
            return;
        } else if (raw_path.len > "/api/v1/jobs//rerun".len and
            std.mem.startsWith(u8, raw_path, "/api/v1/jobs/") and std.mem.endsWith(u8, raw_path, "/rerun"))
        {
            const id = raw_path["/api/v1/jobs/".len .. raw_path.len - "/rerun".len];
            try handleJobRerun(allocator, fd, id);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/v1/jobs/import") or std.mem.eql(u8, raw_path, "/api/jobs/import")) {
            try handleJobImport(allocator, fd, req);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/v1/jobs") or std.mem.eql(u8, raw_path, "/api/jobs")) {
            // CI/CD 核心：异步 Job 提交出口
            try handleAsyncJobSubmit(allocator, fd, req);
            return;
        } else if (std.mem.startsWith(u8, raw_path, "/api/start")) {
            try handleAsyncJobSubmit(allocator, fd, req);
            return;
        } else if (std.mem.eql(u8, raw_path, "/api/stop") or std.mem.startsWith(u8, raw_path, stop_query)) {
            const id = if (std.mem.startsWith(u8, raw_path, stop_query)) raw_path[stop_query.len..] else null;
            const stopped = requestJobStop(id);
            try sendJsonResponse(fd, if (stopped) 200 else 409, if (stopped)
                "{\"status\":\"ok\",\"message\":\"Stop requested\"}"
            else
                "{\"status\":\"error\",\"message\":\"No matching job is running\"}");
            return;
        }
    }

    try sendNotFound(fd);
}
