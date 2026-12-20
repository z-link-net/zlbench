//! 地址解析：IPv4/IPv6 双栈 DNS 与 sockaddr 转换。
const std = @import("std");
const time = @import("../stats/time.zig");
const guard = @import("../security/guard.zig");

pub const c = @cImport({
    @cInclude("arpa/inet.h");
    @cInclude("netdb.h");
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
});

pub const IpFamily = enum {
    ipv4,
    ipv6,
};

pub const ResolvedAddress = struct {
    family: IpFamily,
    ip_str: []const u8,
    port: u16,

    pub fn toSockAddr(self: *const ResolvedAddress) ?c.sockaddr_storage {
        var storage: c.sockaddr_storage = std.mem.zeroes(c.sockaddr_storage);
        var ip_buf: [128]u8 = undefined;
        if (self.ip_str.len >= ip_buf.len) return null;
        @memcpy(ip_buf[0..self.ip_str.len], self.ip_str);
        ip_buf[self.ip_str.len] = 0;

        if (self.family == .ipv4) {
            var sin: *c.sockaddr_in = @ptrCast(&storage);
            sin.sin_family = c.AF_INET;
            sin.sin_port = std.mem.nativeToBig(u16, self.port);
            if (c.inet_pton(c.AF_INET, ip_buf[0..self.ip_str.len :0].ptr, &sin.sin_addr) <= 0) return null;
            return storage;
        } else {
            var sin6: *c.sockaddr_in6 = @ptrCast(&storage);
            sin6.sin6_family = c.AF_INET6;
            sin6.sin6_port = std.mem.nativeToBig(u16, self.port);
            if (c.inet_pton(c.AF_INET6, ip_buf[0..self.ip_str.len :0].ptr, &sin6.sin6_addr) <= 0) return null;
            return storage;
        }
    }
};

/// 双栈套接字地址 + 长度（引擎层统一使用，避免 sockaddr_in 与 AF_INET6 套接字混用）
pub const SockAddr = struct {
    sa: c.sockaddr_storage,
    len: c.socklen_t,

    pub fn family(self: *const SockAddr) c_int {
        return self.sa.ss_family;
    }
};

/// 将 IPv4/IPv6 字面量解析为套接字地址（零分配，带长度守卫，fail-closed）
/// 解析失败（非字面量/超长/非法字符）返回 null，调用方必须显式报错，不得静默降级
pub fn parseIpLiteral(ip_str: []const u8, port: u16) ?SockAddr {
    var zbuf: [64]u8 = undefined;
    if (ip_str.len == 0 or ip_str.len >= zbuf.len) return null;
    @memcpy(zbuf[0..ip_str.len], ip_str);
    zbuf[ip_str.len] = 0;

    var out: SockAddr = undefined;
    @memset(std.mem.asBytes(&out.sa), 0);

    var sa4: *c.sockaddr_in = @ptrCast(&out.sa);
    sa4.sin_family = c.AF_INET;
    sa4.sin_port = std.mem.nativeToBig(u16, port);
    if (c.inet_pton(c.AF_INET, &zbuf, &sa4.sin_addr) == 1) {
        out.len = @sizeOf(c.sockaddr_in);
        return out;
    }

    @memset(std.mem.asBytes(&out.sa), 0);
    var sa6: *c.sockaddr_in6 = @ptrCast(&out.sa);
    sa6.sin6_family = c.AF_INET6;
    sa6.sin6_port = std.mem.nativeToBig(u16, port);
    if (c.inet_pton(c.AF_INET6, &zbuf, &sa6.sin6_addr) == 1) {
        out.len = @sizeOf(c.sockaddr_in6);
        return out;
    }
    return null;
}

/// 解析本地绑定地址（端口置 0），同样支持双栈
pub fn parseBindLiteral(ip_str: []const u8) ?SockAddr {
    return parseIpLiteral(ip_str, 0);
}

pub const ResolvedHost = struct {
    ip: []const u8,
    family: IpFamily,
};

/// 解析目标主机为 IPv4 或 IPv6 地址 (支持 [::1] 语法与双栈 DNS)
pub fn resolveHostDualStack(allocator: std.mem.Allocator, raw_host: []const u8, prefer_ipv6: bool) !ResolvedHost {
    var host = raw_host;
    if (std.mem.startsWith(u8, host, "[") and std.mem.endsWith(u8, host, "]")) {
        host = host[1 .. host.len - 1];
    }

    const host_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{host}, 0);
    defer allocator.free(host_z);

    // 1. 尝试直接作为 IPv4 字面量解析
    var lit4: c.in_addr = undefined;
    if (c.inet_pton(c.AF_INET, host_z.ptr, &lit4) == 1) {
        if (guard.isMetadataOrLinkLocal(host)) return error.MetadataEndpointBlocked;
        return .{ .ip = try allocator.dupe(u8, host), .family = .ipv4 };
    }

    // 2. 尝试直接作为 IPv6 字面量解析
    var lit6: c.in6_addr = undefined;
    if (c.inet_pton(c.AF_INET6, host_z.ptr, &lit6) == 1) {
        if (guard.isMetadataOrLinkLocal(host)) return error.MetadataEndpointBlocked;
        return .{ .ip = try allocator.dupe(u8, host), .family = .ipv6 };
    }

    // 3. DNS getaddrinfo 双栈解析 (AF_UNSPEC)
    var hints: c.addrinfo = std.mem.zeroes(c.addrinfo);
    hints.ai_family = c.AF_UNSPEC;
    hints.ai_socktype = c.SOCK_STREAM;
    var res: ?*c.addrinfo = null;

    if (c.getaddrinfo(host_z.ptr, null, &hints, &res) != 0 or res == null) {
        return error.DnsResolutionFailed;
    }
    defer c.freeaddrinfo(res);

    var chosen: ?*c.addrinfo = null;
    var cur = res;
    while (cur) |ai| {
        if (prefer_ipv6 and ai.ai_family == c.AF_INET6) {
            chosen = ai;
            break;
        } else if (!prefer_ipv6 and ai.ai_family == c.AF_INET) {
            chosen = ai;
            break;
        }
        cur = ai.ai_next;
    }

    if (chosen == null) {
        chosen = res;
    }

    const ai = chosen.?;
    var out: [128]u8 = undefined;

    if (ai.ai_family == c.AF_INET6) {
        const sa6: *const c.sockaddr_in6 = @ptrCast(@alignCast(ai.ai_addr));
        const p = c.inet_ntop(c.AF_INET6, @ptrCast(@constCast(&sa6.sin6_addr)), &out, out.len);
        if (p == null) return error.DnsResolutionFailed;
        const s = std.mem.span(@as([*c]const u8, @ptrCast(p)));
        if (guard.isMetadataOrLinkLocal(s)) return error.MetadataEndpointBlocked;
        return .{ .ip = try allocator.dupe(u8, s), .family = .ipv6 };
    } else {
        const sa4: *const c.sockaddr_in = @ptrCast(@alignCast(ai.ai_addr));
        const p = c.inet_ntop(c.AF_INET, @ptrCast(@constCast(&sa4.sin_addr)), &out, out.len);
        if (p == null) return error.DnsResolutionFailed;
        const s = std.mem.span(@as([*c]const u8, @ptrCast(p)));
        if (guard.isMetadataOrLinkLocal(s)) return error.MetadataEndpointBlocked;
        return .{ .ip = try allocator.dupe(u8, s), .family = .ipv4 };
    }
}

/// 仅当 raw_host 为 IP 字面量（如 "127.0.0.1"、"[::1]"、"::1"）时解析，不发起任何 DNS 查询。
pub fn parseIpLiteralOnly(allocator: std.mem.Allocator, raw_host: []const u8) !?ResolvedHost {
    var host = raw_host;
    if (std.mem.startsWith(u8, host, "[") and std.mem.endsWith(u8, host, "]")) {
        host = host[1 .. host.len - 1];
    }
    const host_z = try std.fmt.allocPrintSentinel(allocator, "{s}", .{host}, 0);
    defer allocator.free(host_z);

    var lit4: c.in_addr = undefined;
    if (c.inet_pton(c.AF_INET, host_z.ptr, &lit4) == 1) {
        if (guard.isMetadataOrLinkLocal(host)) return error.MetadataEndpointBlocked;
        return .{ .ip = try allocator.dupe(u8, host), .family = .ipv4 };
    }

    var lit6: c.in6_addr = undefined;
    if (c.inet_pton(c.AF_INET6, host_z.ptr, &lit6) == 1) {
        if (guard.isMetadataOrLinkLocal(host)) return error.MetadataEndpointBlocked;
        return .{ .ip = try allocator.dupe(u8, host), .family = .ipv6 };
    }

    return null;
}

const ZstackDnsResolveStartFn = *const fn (name: ?[*]const u8, name_len: usize, timeout_ms: u32, out_query: ?*?*anyopaque) callconv(.c) i32;
const ZstackDnsResolvePollFn = *const fn (query: ?*anyopaque, addresses: ?[*][4]u8, capacity: usize, out_count: ?*usize, out_status: ?*u32) callconv(.c) i32;
const ZstackDnsResolveAaaaStartFn = *const fn (name: ?[*]const u8, name_len: usize, timeout_ms: u32, out_query: ?*?*anyopaque) callconv(.c) i32;
const ZstackDnsResolveAaaaPollFn = *const fn (query: ?*anyopaque, addresses: ?[*][16]u8, capacity: usize, out_count: ?*usize, out_status: ?*u32) callconv(.c) i32;
const ZstackDnsResolveCloseFn = *const fn (query: ?*anyopaque) callconv(.c) i32;
const ZstackEngineCreateFn = *const fn (config: ?*anyopaque) callconv(.c) i32;
const ZstackPollOneFn = *const fn (timeout_ms: i32) callconv(.c) i32;

fn resolveAWithZlstack(
    allocator: std.mem.Allocator,
    lib: *std.DynLib,
    fn_poll_one: ZstackPollOneFn,
    fn_close: ZstackDnsResolveCloseFn,
    host: []const u8,
) !ResolvedHost {
    const fn_start = lib.lookup(ZstackDnsResolveStartFn, "zstack_dns_resolve_start") orelse return error.ZlstackSymbolMissing;
    const fn_poll = lib.lookup(ZstackDnsResolvePollFn, "zstack_dns_resolve_poll") orelse return error.ZlstackSymbolMissing;

    var query: ?*anyopaque = null;
    const start_rc = fn_start(host.ptr, host.len, 5000, &query);
    if (start_rc != 0 or query == null) return error.ZlstackDnsStartFailed;
    defer _ = fn_close(query);

    var addrs: [8][4]u8 = undefined;
    var count: usize = 0;
    var status: u32 = 0;
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        _ = fn_poll_one(0);
        const poll_rc = fn_poll(query, &addrs, 8, &count, &status);
        if (poll_rc != 0) return error.ZlstackDnsPollFailed;
        if (status == 1) break;
        if (status != 0) return error.ZlstackDnsResolutionFailed;
        time.sleepNs(10_000_000);
    }
    if (status != 1 or count == 0) return error.ZlstackDnsTimeout;

    const ip_buf = try std.fmt.allocPrint(allocator, "{d}.{d}.{d}.{d}", .{
        addrs[0][0], addrs[0][1], addrs[0][2], addrs[0][3],
    });
    if (guard.isMetadataOrLinkLocal(ip_buf)) {
        allocator.free(ip_buf);
        return error.MetadataEndpointBlocked;
    }
    return .{ .ip = ip_buf, .family = .ipv4 };
}

fn resolveAaaaWithZlstack(
    allocator: std.mem.Allocator,
    lib: *std.DynLib,
    fn_poll_one: ZstackPollOneFn,
    fn_close: ZstackDnsResolveCloseFn,
    host: []const u8,
) !ResolvedHost {
    const fn_start = lib.lookup(ZstackDnsResolveAaaaStartFn, "zstack_dns_resolve_aaaa_start") orelse return error.ZlstackSymbolMissing;
    const fn_poll = lib.lookup(ZstackDnsResolveAaaaPollFn, "zstack_dns_resolve_aaaa_poll") orelse return error.ZlstackSymbolMissing;

    var query: ?*anyopaque = null;
    const start_rc = fn_start(host.ptr, host.len, 5000, &query);
    if (start_rc != 0 or query == null) return error.ZlstackDnsStartFailed;
    defer _ = fn_close(query);

    var addrs: [8][16]u8 = undefined;
    var count: usize = 0;
    var status: u32 = 0;
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        _ = fn_poll_one(0);
        const poll_rc = fn_poll(query, &addrs, 8, &count, &status);
        if (poll_rc != 0) return error.ZlstackDnsPollFailed;
        if (status == 1) break;
        if (status != 0) return error.ZlstackDnsResolutionFailed;
        time.sleepNs(10_000_000);
    }
    if (status != 1 or count == 0) return error.ZlstackDnsTimeout;

    var out: [128]u8 = undefined;
    const p = c.inet_ntop(c.AF_INET6, @ptrCast(&addrs[0]), &out, out.len);
    if (p == null) return error.DnsResolutionFailed;
    const s = std.mem.span(@as([*c]const u8, @ptrCast(p)));
    if (guard.isMetadataOrLinkLocal(s)) return error.MetadataEndpointBlocked;
    return .{ .ip = try allocator.dupe(u8, s), .family = .ipv6 };
}

/// 使用 zlstack 用户态 SDK 解析域名，绝不调用 getaddrinfo。
pub fn resolveHostZlstack(allocator: std.mem.Allocator, host: []const u8) !ResolvedHost {
    return resolveHostZlstackDual(allocator, host, false);
}

pub fn resolveHostZlstackDual(allocator: std.mem.Allocator, host: []const u8, prefer_ipv6: bool) !ResolvedHost {
    if (try parseIpLiteralOnly(allocator, host)) |res| return res;

    const sdk_env = std.c.getenv("ZLSTACK_SDK_LIB");
    const sdk_path = if (sdk_env) |p| std.mem.span(p) else "libzlstack_sdk.so";
    var lib = std.DynLib.open(sdk_path) catch return error.ZlstackSdkUnavailable;
    defer lib.close();

    const fn_create = lib.lookup(ZstackEngineCreateFn, "zstack_engine_create") orelse return error.ZlstackSymbolMissing;
    const fn_poll_one = lib.lookup(ZstackPollOneFn, "zstack_poll_one") orelse return error.ZlstackSymbolMissing;
    const fn_close = lib.lookup(ZstackDnsResolveCloseFn, "zstack_dns_resolve_close") orelse return error.ZlstackSymbolMissing;

    _ = fn_create(null);

    if (prefer_ipv6) {
        if (resolveAaaaWithZlstack(allocator, &lib, fn_poll_one, fn_close, host)) |res| {
            return res;
        } else |_| {
            return resolveAWithZlstack(allocator, &lib, fn_poll_one, fn_close, host);
        }
    } else {
        if (resolveAWithZlstack(allocator, &lib, fn_poll_one, fn_close, host)) |res| {
            return res;
        } else |_| {
            return resolveAaaaWithZlstack(allocator, &lib, fn_poll_one, fn_close, host);
        }
    }
}

test "address: parseIpLiteral dual stack and guards" {
    const v4 = parseIpLiteral("127.0.0.1", 8080).?;
    try std.testing.expectEqual(c.AF_INET, v4.family());
    try std.testing.expectEqual(@as(c.socklen_t, @sizeOf(c.sockaddr_in)), v4.len);

    const v6 = parseIpLiteral("::1", 8080).?;
    try std.testing.expectEqual(c.AF_INET6, v6.family());
    try std.testing.expectEqual(@as(c.socklen_t, @sizeOf(c.sockaddr_in6)), v6.len);

    // 空串/主机名/超长输入必须 fail-closed 返回 null
    try std.testing.expect(parseIpLiteral("", 80) == null);
    try std.testing.expect(parseIpLiteral("not-an-ip", 80) == null);
    var big: [80]u8 = undefined;
    @memset(&big, 'a');
    try std.testing.expect(parseIpLiteral(&big, 80) == null);
}

test "address: IPv4 and IPv6 literal resolution" {
    const allocator = std.testing.allocator;

    const r1 = try resolveHostDualStack(allocator, "127.0.0.1", false);
    defer allocator.free(r1.ip);
    try std.testing.expectEqual(IpFamily.ipv4, r1.family);
    try std.testing.expectEqualStrings("127.0.0.1", r1.ip);

    const r2 = try resolveHostDualStack(allocator, "[::1]", true);
    defer allocator.free(r2.ip);
    try std.testing.expectEqual(IpFamily.ipv6, r2.family);
    try std.testing.expectEqualStrings("::1", r2.ip);

    const r3 = try resolveHostDualStack(allocator, "2001:db8::1", true);
    defer allocator.free(r3.ip);
    try std.testing.expectEqual(IpFamily.ipv6, r3.family);
    try std.testing.expectEqualStrings("2001:db8::1", r3.ip);
}

test "address: parseIpLiteralOnly identifies literals without DNS" {
    const allocator = std.testing.allocator;

    const r1 = (try parseIpLiteralOnly(allocator, "127.0.0.1")).?;
    defer allocator.free(r1.ip);
    try std.testing.expectEqual(IpFamily.ipv4, r1.family);
    try std.testing.expectEqualStrings("127.0.0.1", r1.ip);

    const r2 = (try parseIpLiteralOnly(allocator, "[::1]")).?;
    defer allocator.free(r2.ip);
    try std.testing.expectEqual(IpFamily.ipv6, r2.family);
    try std.testing.expectEqualStrings("::1", r2.ip);

    try std.testing.expectEqual(@as(?ResolvedHost, null), try parseIpLiteralOnly(allocator, "example.com"));
    try std.testing.expectEqual(@as(?ResolvedHost, null), try parseIpLiteralOnly(allocator, "localhost"));
}

test "address: resolution blocks metadata and link-local literals" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.MetadataEndpointBlocked, resolveHostDualStack(allocator, "169.254.169.254", false));
    try std.testing.expectError(error.MetadataEndpointBlocked, resolveHostDualStack(allocator, "[::ffff:169.254.169.254]", true));
    try std.testing.expectError(error.MetadataEndpointBlocked, parseIpLiteralOnly(allocator, "169.254.169.254"));
}
