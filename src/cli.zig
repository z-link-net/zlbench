const std = @import("std");

pub const c = @cImport({
    @cInclude("arpa/inet.h");
    @cInclude("netdb.h");
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
});

/// 解析目标主机为 IPv4 地址：已是字面量则原样返回，否则 getaddrinfo 解析。
/// 返回的切片生命周期：字面量情形复用 argv 内存；解析情形归调用方所有（allocator 释放）。
pub fn resolveHostIpv4(allocator: std.mem.Allocator, host: []const u8) ![]const u8 {
    const host_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{host}, 0);
    defer allocator.free(host_z);
    var lit: c.in_addr = undefined;
    if (c.inet_pton(c.AF_INET, host_z.ptr, &lit) == 1) {
        return host;
    }
    var hints: c.addrinfo = std.mem.zeroes(c.addrinfo);
    hints.ai_family = c.AF_INET;
    hints.ai_socktype = c.SOCK_STREAM;
    var res: ?*c.addrinfo = null;
    if (c.getaddrinfo(host_z.ptr, null, &hints, &res) != 0 or res == null) return error.DnsResolutionFailed;
    defer c.freeaddrinfo(res);
    const ai = res.?;
    const sa: *const c.sockaddr_in = @ptrCast(@alignCast(ai.*.ai_addr));
    var out: [64]u8 = undefined;
    const p = c.inet_ntop(c.AF_INET, @constCast(@ptrCast(&sa.*.sin_addr)), &out, out.len);
    if (p == null) return error.DnsResolutionFailed;
    const s: []const u8 = std.mem.span(@as([*c]const u8, @ptrCast(p)));
    return try allocator.dupe(u8, s);
}

pub const Protocol = enum {
    h1,
    h2,
    h3,
    auto,

    pub fn parse(s: []const u8) ?Protocol {
        if (std.ascii.eqlIgnoreCase(s, "h1") or std.ascii.eqlIgnoreCase(s, "http1") or std.ascii.eqlIgnoreCase(s, "http/1.1")) return .h1;
        if (std.ascii.eqlIgnoreCase(s, "h2") or std.ascii.eqlIgnoreCase(s, "http2") or std.ascii.eqlIgnoreCase(s, "http/2")) return .h2;
        if (std.ascii.eqlIgnoreCase(s, "h3") or std.ascii.eqlIgnoreCase(s, "http3") or std.ascii.eqlIgnoreCase(s, "http/3")) return .h3;
        if (std.ascii.eqlIgnoreCase(s, "auto")) return .auto;
        return null;
    }
};

pub const ParsedUrl = struct {
    scheme: []const u8,
    host: []const u8,
    port: u16,
    path: []const u8,
    is_tls: bool,

    pub fn parse(url: []const u8) !ParsedUrl {
        var scheme: []const u8 = "http";
        var rest = url;
        var is_tls = false;

        if (std.mem.startsWith(u8, url, "https://")) {
            scheme = "https";
            rest = url["https://".len..];
            is_tls = true;
        } else if (std.mem.startsWith(u8, url, "http://")) {
            scheme = "http";
            rest = url["http://".len..];
            is_tls = false;
        }

        var host: []const u8 = "";
        var port: u16 = if (is_tls) 443 else 80;
        var path: []const u8 = "/";

        if (std.mem.indexOfScalar(u8, rest, '/')) |path_idx| {
            host = rest[0..path_idx];
            path = rest[path_idx..];
        } else {
            host = rest;
            path = "/";
        }

        if (std.mem.indexOfScalar(u8, host, ':')) |colon_idx| {
            const port_str = host[colon_idx + 1 ..];
            port = try std.fmt.parseInt(u16, port_str, 10);
            host = host[0..colon_idx];
        }

        return ParsedUrl{
            .scheme = scheme,
            .host = host,
            .port = port,
            .path = path,
            .is_tls = is_tls,
        };
    }
};

pub const Config = struct {
    url: ParsedUrl,
    raw_url: []const u8,
    // 目标 IPv4 地址（字面量或 DNS 解析结果），引擎建立连接使用；
    // url.host 保留用于 Host 头 / SNI
    target_ip: []const u8 = "",
    connections: usize = 100,
    streams: usize = 1,
    threads: usize = 4,
    duration_s: f64 = 10.0,
    warmup_s: f64 = 0.0,
    timeout_s: f64 = 10.0,
    bind_ip: ?[]const u8 = null,
    pipeline: usize = 1,
    proto: Protocol = .auto,
    rate_limit: u32 = 0,
    show_latency: bool = false,
    json_output: bool = false,
    cpu_offset: usize = 0,
    method: []const u8 = "GET",
    headers: []const []const u8 = &.{},
    data: ?[]const u8 = null,
    // 放宽校验门禁：保留守恒/窗口检查，但忽略非 2xx 与传输错误导致的 fail-closed
    tolerate_errors: bool = false,

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        if (self.headers.len > 0) {
            allocator.free(self.headers);
            self.headers = &.{};
        }
    }

    pub fn parseArgs(allocator: std.mem.Allocator, args: []const []const u8) !Config {
        var config = Config{
            .url = undefined,
            .raw_url = "",
            .threads = @max(1, std.Thread.getCpuCount() catch 4),
        };

        var headers_list: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer headers_list.deinit(allocator);
        var method_explicit = false;

        var i: usize = 1;
        var raw_url: ?[]const u8 = null;

        while (i < args.len) : (i += 1) {
            const arg = args[i];

            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                printHelp();
                std.process.exit(0);
            } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--connections")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.connections = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--streams")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.streams = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, arg, "-P") or std.mem.eql(u8, arg, "--pipeline")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.pipeline = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--threads")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.threads = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--duration")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.duration_s = try parseDuration(args[i]);
            } else if (std.mem.eql(u8, arg, "--warmup")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.warmup_s = try parseDuration(args[i]);
            } else if (std.mem.eql(u8, arg, "--timeout")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.timeout_s = try parseDuration(args[i]);
            } else if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--bind")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.bind_ip = args[i];
            } else if (std.mem.eql(u8, arg, "--cpu-offset")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.cpu_offset = try std.fmt.parseInt(usize, args[i], 10);
            } else if (std.mem.eql(u8, arg, "-H") or std.mem.eql(u8, arg, "--header")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                try headers_list.append(allocator, args[i]);
            } else if (std.mem.eql(u8, arg, "-X") or std.mem.eql(u8, arg, "--method")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.method = args[i];
                method_explicit = true;
            } else if (std.mem.eql(u8, arg, "--data") or std.mem.eql(u8, arg, "--body")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.data = args[i];
                if (!method_explicit) {
                    config.method = "POST";
                }
            } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--proto")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.proto = Protocol.parse(args[i]) orelse return error.InvalidProtocol;
            } else if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--rate")) {
                i += 1;
                if (i >= args.len) return error.MissingArgumentValue;
                config.rate_limit = try std.fmt.parseInt(u32, args[i], 10);
            } else if (std.mem.eql(u8, arg, "--latency")) {
                config.show_latency = true;
            } else if (std.mem.eql(u8, arg, "--tolerate-errors")) {
                config.tolerate_errors = true;
            } else if (std.mem.eql(u8, arg, "--json")) {
                config.json_output = true;
            } else if (std.mem.eql(u8, arg, "--h1")) {
                config.proto = .h1;
            } else if (std.mem.eql(u8, arg, "--h2")) {
                config.proto = .h2;
            } else if (std.mem.eql(u8, arg, "--h3")) {
                config.proto = .h3;
            } else if (raw_url == null and !std.mem.startsWith(u8, arg, "-")) {
                raw_url = arg;
            } else {
                std.debug.print("Error: Unknown argument '{s}'\n", .{arg});
                return error.InvalidArgument;
            }
        }

        config.headers = try headers_list.toOwnedSlice(allocator);

        if (raw_url == null) {
            printHelp();
            return error.MissingUrl;
        }

        config.raw_url = raw_url.?;
        config.url = try ParsedUrl.parse(raw_url.?);
        config.target_ip = config.url.host;

        // 如果未指定协议，按 URL 推断：https 默认 HTTP/2（主流兼容），h3 需显式 --h3
        if (config.proto == .auto) {
            if (config.url.is_tls) {
                config.proto = .h2;
            } else {
                config.proto = .h1;
            }
        }

        // 数值参数校验：fail-closed，避免静默空跑或非法配置
        if (config.connections == 0) {
            std.debug.print("Error: --connections must be > 0\n", .{});
            return error.InvalidArgument;
        }
        if (config.threads == 0) {
            std.debug.print("Error: --threads must be > 0\n", .{});
            return error.InvalidArgument;
        }
        if (config.streams == 0) {
            std.debug.print("Error: --streams must be > 0\n", .{});
            return error.InvalidArgument;
        }
        if (!std.math.isFinite(config.duration_s) or config.duration_s <= 0.0) {
            std.debug.print("Error: --duration must be > 0\n", .{});
            return error.InvalidArgument;
        }
        if (!std.math.isFinite(config.warmup_s) or config.warmup_s < 0.0) {
            std.debug.print("Error: --warmup must be >= 0\n", .{});
            return error.InvalidArgument;
        }
        if (!std.math.isFinite(config.timeout_s) or config.timeout_s <= 0.0) {
            std.debug.print("Error: --timeout must be > 0\n", .{});
            return error.InvalidArgument;
        }

        return config;
    }

    fn parseDuration(s: []const u8) !f64 {
        if (s.len == 0) return error.InvalidDuration;
        if (std.mem.endsWith(u8, s, "ms")) {
            const v = try std.fmt.parseFloat(f64, s[0 .. s.len - 2]);
            return v / 1000.0;
        } else if (std.mem.endsWith(u8, s, "us")) {
            const v = try std.fmt.parseFloat(f64, s[0 .. s.len - 2]);
            return v / 1_000_000.0;
        } else if (std.mem.endsWith(u8, s, "s")) {
            return try std.fmt.parseFloat(f64, s[0 .. s.len - 1]);
        } else if (std.mem.endsWith(u8, s, "m")) {
            const v = try std.fmt.parseFloat(f64, s[0 .. s.len - 1]);
            return v * 60.0;
        } else if (std.mem.endsWith(u8, s, "h")) {
            const v = try std.fmt.parseFloat(f64, s[0 .. s.len - 1]);
            return v * 3600.0;
        } else if (std.mem.endsWith(u8, s, "d")) {
            const v = try std.fmt.parseFloat(f64, s[0 .. s.len - 1]);
            return v * 86400.0;
        } else {
            // 纯数字视为秒（向后兼容）
            return try std.fmt.parseFloat(f64, s);
        }
    }

    pub fn printHelp() void {
        const help_text =
            \\zlbench - High-Performance HTTP/1.1, HTTP/2, HTTP/3 Benchmarking Tool
            \\
            \\Usage: zlbench [options] <url>
            \\
            \\Options:
            \\  -c, --connections <int>    Total concurrent connections (default: 100)
            \\  -s, --streams <int>        Concurrent streams per connection (H2 & H3, default: 1)
            \\  -P, --pipeline <int>       Pipelined in-flight requests per conn (H1, default: 1)
            \\  -t, --threads <int>        Number of worker threads (default: CPU cores)
            \\  -d, --duration <time>      Benchmark duration, e.g. 10s, 30s, 2m, 1h (default: 10s)
            \\      --warmup <time>       Warmup duration before timed measurement (default: 0)
            \\      --timeout <time>      Per-connection inactivity timeout (default: 10s)
            \\  -b, --bind <ip>            Source IPv4 address to bind (for multi-IP routing)
            \\      --cpu-offset <int>     Starting CPU core ID for worker affinity (default: 0)
            \\  -H, --header <string>      Custom header (e.g. "Authorization: Bearer ...")
            \\  -X, --method <METHOD>      HTTP method, e.g. GET, POST, PUT (default: GET)
            \\      --data, --body <str>   HTTP request payload body (defaults method to POST)
            \\  -p, --proto <h1|h2|h3>     Explicit protocol (default: auto from scheme/port)
            \\      --h1                   Shorthand for --proto h1
            \\      --h2                   Shorthand for --proto h2
            \\      --h3                   Shorthand for --proto h3
            \\  -r, --rate <int>           Rate limit in QPS (0 = unlimited / full blast)
            \\      --latency              Print detailed percentile latency table
            \\      --tolerate-errors      Keep counting but relax fail-closed gating
            \\                            (ignore non-2xx statuses and transport errors)
            \\      --json                 Output machine-readable JSON metrics report
            \\  -h, --help                 Display this help message
            \\
            \\Examples:
            \\  zlbench -c 1000 -d 30s http://192.168.2.148:8080/
            \\  zlbench -c 1000 -s 10 -t 4 -d 30s https://bench.example.com/  (auto: h2)
            \\  zlbench -c 1000 -s 50 -t 4 -d 30s --bind 192.168.2.31 --h3 https://192.168.2.148:8443/
            \\
        ;
        std.debug.print("{s}", .{help_text});
    }
};

test "ParsedUrl with port and path" {
    const u = try ParsedUrl.parse("https://192.168.2.148:8443/api/test");
    try std.testing.expectEqualStrings("https", u.scheme);
    try std.testing.expectEqualStrings("192.168.2.148", u.host);
    try std.testing.expectEqual(@as(u16, 8443), u.port);
    try std.testing.expectEqualStrings("/api/test", u.path);
    try std.testing.expect(u.is_tls);
}

test "Config argument parsing" {
    const args = [_][]const u8{
        "zlbench",
        "-c", "500",
        "-s", "20",
        "-t", "2",
        "-d", "15s",
        "-b", "192.168.2.31",
        "--h3",
        "https://192.168.2.148:8443/",
    };
    const cfg = try Config.parseArgs(std.testing.allocator, &args);
    try std.testing.expectEqual(@as(usize, 500), cfg.connections);
    try std.testing.expectEqual(@as(usize, 20), cfg.streams);
    try std.testing.expectEqual(@as(usize, 2), cfg.threads);
    try std.testing.expectEqual(@as(f64, 15.0), cfg.duration_s);
    try std.testing.expectEqualStrings("192.168.2.31", cfg.bind_ip.?);
    try std.testing.expectEqual(Protocol.h3, cfg.proto);
    try std.testing.expectEqual(@as(u16, 8443), cfg.url.port);
}

test "parseDuration supports h/d/us and bare seconds" {
    try std.testing.expectEqual(@as(f64, 3600.0), try Config.parseDuration("1h"));
    try std.testing.expectEqual(@as(f64, 86400.0), try Config.parseDuration("1d"));
    try std.testing.expectEqual(@as(f64, 90.0), try Config.parseDuration("1.5m"));
    try std.testing.expectEqual(@as(f64, 30.0), try Config.parseDuration("30"));
    try std.testing.expectApproxEqAbs(@as(f64, 0.000001), try Config.parseDuration("1us"), 1e-12);
}

test "Config rejects zero connections" {
    const args = [_][]const u8{ "zlbench", "-c", "0", "http://127.0.0.1/" };
    try std.testing.expectError(error.InvalidArgument, Config.parseArgs(std.testing.allocator, &args));
}

test "Config rejects zero duration" {
    const args = [_][]const u8{ "zlbench", "-d", "0s", "http://127.0.0.1/" };
    try std.testing.expectError(error.InvalidArgument, Config.parseArgs(std.testing.allocator, &args));
}

test "Config rejects nonfinite duration" {
    const args = [_][]const u8{ "zlbench", "-d", "nan", "http://127.0.0.1/" };
    try std.testing.expectError(error.InvalidArgument, Config.parseArgs(std.testing.allocator, &args));
}

test "Config rejects zero threads" {
    const args = [_][]const u8{ "zlbench", "-t", "0", "http://127.0.0.1/" };
    try std.testing.expectError(error.InvalidArgument, Config.parseArgs(std.testing.allocator, &args));
}

test "Config rejects zero streams" {
    const args = [_][]const u8{ "zlbench", "-s", "0", "http://127.0.0.1/" };
    try std.testing.expectError(error.InvalidArgument, Config.parseArgs(std.testing.allocator, &args));
}

test "Config accepts --warmup" {
    const args = [_][]const u8{ "zlbench", "--warmup", "2s", "-d", "10s", "http://127.0.0.1/" };
    const cfg = try Config.parseArgs(std.testing.allocator, &args);
    try std.testing.expectEqual(@as(f64, 2.0), cfg.warmup_s);
}

test "Config accepts --cpu-offset" {
    const args = [_][]const u8{ "zlbench", "--cpu-offset", "4", "-d", "10s", "http://127.0.0.1/" };
    const cfg = try Config.parseArgs(std.testing.allocator, &args);
    try std.testing.expectEqual(@as(usize, 4), cfg.cpu_offset);
}

test "Config accepts -H, -X, and --data" {
    const args = [_][]const u8{
        "zlbench",
        "-X", "POST",
        "-H", "Authorization: Bearer test-token",
        "-H", "Content-Type: application/json",
        "--data", "{\"msg\":\"hello\"}",
        "-d", "5s",
        "http://127.0.0.1:8080/api",
    };
    var cfg = try Config.parseArgs(std.testing.allocator, &args);
    defer cfg.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("POST", cfg.method);
    try std.testing.expectEqual(@as(usize, 2), cfg.headers.len);
    try std.testing.expectEqualStrings("Authorization: Bearer test-token", cfg.headers[0]);
    try std.testing.expectEqualStrings("Content-Type: application/json", cfg.headers[1]);
    try std.testing.expectEqualStrings("{\"msg\":\"hello\"}", cfg.data.?);
}
