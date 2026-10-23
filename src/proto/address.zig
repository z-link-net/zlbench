const std = @import("std");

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
        return .{ .ip = try allocator.dupe(u8, host), .family = .ipv4 };
    }

    // 2. 尝试直接作为 IPv6 字面量解析
    var lit6: c.in6_addr = undefined;
    if (c.inet_pton(c.AF_INET6, host_z.ptr, &lit6) == 1) {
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
        const p = c.inet_ntop(c.AF_INET6, @constCast(@ptrCast(&sa6.sin6_addr)), &out, out.len);
        if (p == null) return error.DnsResolutionFailed;
        const s = std.mem.span(@as([*c]const u8, @ptrCast(p)));
        return .{ .ip = try allocator.dupe(u8, s), .family = .ipv6 };
    } else {
        const sa4: *const c.sockaddr_in = @ptrCast(@alignCast(ai.ai_addr));
        const p = c.inet_ntop(c.AF_INET, @constCast(@ptrCast(&sa4.sin_addr)), &out, out.len);
        if (p == null) return error.DnsResolutionFailed;
        const s = std.mem.span(@as([*c]const u8, @ptrCast(p)));
        return .{ .ip = try allocator.dupe(u8, s), .family = .ipv4 };
    }
}

test "IPv4 and IPv6 literal resolution" {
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
