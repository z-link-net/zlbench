//! WebUI 编译期嵌入的静态资源。
const std = @import("std");

/// WebUI 编译期嵌入资源。
/// `src/webui/assets/` 是唯一事实来源：运行时优先读文件系统（支持热更新），
/// 文件缺失时（独立二进制部署）回退到这里的嵌入副本，避免再维护一份手写 HTML。
pub const INDEX_HTML: []const u8 = @embedFile("assets/index.html");
pub const STYLES_CSS: []const u8 = @embedFile("assets/styles.css");
pub const JS_STATE: []const u8 = @embedFile("assets/js/state.js");
pub const JS_I18N: []const u8 = @embedFile("assets/js/i18n.js");
pub const JS_CORE: []const u8 = @embedFile("assets/js/core.js");
pub const JS_CHART: []const u8 = @embedFile("assets/js/chart.js");
pub const JS_ENDPOINTS: []const u8 = @embedFile("assets/js/endpoints.js");
pub const JS_NODES: []const u8 = @embedFile("assets/js/nodes.js");
pub const JS_HISTORY: []const u8 = @embedFile("assets/js/history.js");
pub const JS_CI: []const u8 = @embedFile("assets/js/ci.js");
pub const JS_RUNNER: []const u8 = @embedFile("assets/js/runner.js");
pub const JS_APP: []const u8 = @embedFile("assets/js/app.js");

const Asset = struct { path: []const u8, body: []const u8 };

const asset_table = [_]Asset{
    .{ .path = "styles.css", .body = STYLES_CSS },
    .{ .path = "js/state.js", .body = JS_STATE },
    .{ .path = "js/i18n.js", .body = JS_I18N },
    .{ .path = "js/core.js", .body = JS_CORE },
    .{ .path = "js/chart.js", .body = JS_CHART },
    .{ .path = "js/endpoints.js", .body = JS_ENDPOINTS },
    .{ .path = "js/nodes.js", .body = JS_NODES },
    .{ .path = "js/history.js", .body = JS_HISTORY },
    .{ .path = "js/ci.js", .body = JS_CI },
    .{ .path = "js/runner.js", .body = JS_RUNNER },
    .{ .path = "js/app.js", .body = JS_APP },
};

/// 把 `/assets/styles.css`、`/styles.css`、`/js/app.js` 等路径映射到嵌入资源；
/// 未知路径返回 null。
pub fn assetForPath(path: []const u8) ?[]const u8 {
    const rel_path = if (std.mem.startsWith(u8, path, "/assets/"))
        path["/assets/".len..]
    else if (std.mem.startsWith(u8, path, "/"))
        path[1..]
    else
        path;
    for (asset_table) |asset| {
        if (std.mem.eql(u8, rel_path, asset.path)) return asset.body;
    }
    return null;
}
