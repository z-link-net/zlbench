//! CLI 纯解析原语：URL 拆解、梯度列表与时长/单位解析。
//!
//! 从 cli.zig 拆出（按参数解析职责重构）。这里只做无副作用的文本解析，
//! 不触碰进程状态或配置装载。

const std = @import("std");

pub const ParsedUrl = struct {
    scheme: []const u8 = "http",
    host: []const u8 = "",
    port: u16 = 80,
    path: []const u8 = "/",
    is_tls: bool = false,
    is_ipv6: bool = false,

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
        } else if (std.mem.startsWith(u8, url, "wss://")) {
            scheme = "wss";
            rest = url["wss://".len..];
            is_tls = true;
        } else if (std.mem.startsWith(u8, url, "ws://")) {
            scheme = "ws";
            rest = url["ws://".len..];
            is_tls = false;
        } else if (std.mem.startsWith(u8, url, "grpcs://")) {
            scheme = "grpcs";
            rest = url["grpcs://".len..];
            is_tls = true;
        } else if (std.mem.startsWith(u8, url, "grpc://")) {
            scheme = "grpc";
            rest = url["grpc://".len..];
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

        var is_ipv6 = false;
        if (std.mem.startsWith(u8, host, "[")) {
            if (std.mem.indexOfScalar(u8, host, ']')) |end_bracket| {
                const ipv6_addr = host[1..end_bracket];
                if (end_bracket + 1 < host.len and host[end_bracket + 1] == ':') {
                    const port_str = host[end_bracket + 2 ..];
                    port = try std.fmt.parseInt(u16, port_str, 10);
                }
                host = ipv6_addr;
                is_ipv6 = true;
            }
        } else if (std.mem.indexOfScalar(u8, host, ':')) |colon_idx| {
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
            .is_ipv6 = is_ipv6,
        };
    }
};

pub fn parseGradients(allocator: std.mem.Allocator, s: []const u8) ![]usize {
    var list: std.ArrayListUnmanaged(usize) = .empty;
    errdefer list.deinit(allocator);

    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t\r\n");
        if (trimmed.len == 0) continue;
        const val = try std.fmt.parseInt(usize, trimmed, 10);
        try list.append(allocator, val);
    }
    if (list.items.len == 0) return error.InvalidArgument;
    return list.toOwnedSlice(allocator);
}

pub fn parseDuration(s: []const u8) !f64 {
    if (s.len == 0) return error.InvalidDuration;
    const v: f64 = if (std.mem.endsWith(u8, s, "ms"))
        (try std.fmt.parseFloat(f64, s[0 .. s.len - 2])) / 1000.0
    else if (std.mem.endsWith(u8, s, "us"))
        (try std.fmt.parseFloat(f64, s[0 .. s.len - 2])) / 1_000_000.0
    else if (std.mem.endsWith(u8, s, "s"))
        try std.fmt.parseFloat(f64, s[0 .. s.len - 1])
    else if (std.mem.endsWith(u8, s, "m"))
        (try std.fmt.parseFloat(f64, s[0 .. s.len - 1])) * 60.0
    else if (std.mem.endsWith(u8, s, "h"))
        (try std.fmt.parseFloat(f64, s[0 .. s.len - 1])) * 3600.0
    else if (std.mem.endsWith(u8, s, "d"))
        (try std.fmt.parseFloat(f64, s[0 .. s.len - 1])) * 86400.0
    else
        try std.fmt.parseFloat(f64, s);

    if (!std.math.isFinite(v) or v < 0.0) return error.InvalidDuration;
    return v;
}

pub fn nextArg(args: []const []const u8, i: *usize) ![]const u8 {
    i.* += 1;
    if (i.* >= args.len) return error.MissingArgumentValue;
    return args[i.*];
}
