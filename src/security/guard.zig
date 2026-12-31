//! 控制面安全护栏（b5f）。
//!
//! 三个独立风险面：
//!   1. 绑定面：ui/agent 默认只听回环；绑定到非回环地址却未配置令牌时拒绝启动。
//!   2. 目标面：REST 请求里的 target_url 是用户可控输入，必须挡住云元数据/链路本地
//!      地址（SSRF 拿 IAM 凭证的经典路径），并支持显式白名单收敛到被测系统。
//!   3. 证据面：拒绝原因要能原样回给调用方，否则 CI 里只会看到 "400 无理由"。
//!
//! 白名单格式（环境变量 ZLBENCH_TARGET_ALLOWLIST，逗号分隔）：
//!   `host`、`host:port`、`10.*`（前缀通配）、`*`（不限制主机，仍挡元数据）
//! 未设置 = 不限制主机（仅靠令牌与绑定面约束）。宁缺毋滥：不猜业务意图，只拦公认危险目标。
const std = @import("std");
const c = @cImport({
    @cInclude("stdlib.h");
    @cInclude("arpa/inet.h");
});

pub const Target = struct {
    scheme: []const u8,
    host: []const u8,
    port: u16,
};

pub const Verdict = enum { allowed, bad_scheme, metadata_endpoint, not_allowlisted };

pub fn verdictName(v: Verdict) []const u8 {
    return switch (v) {
        .allowed => "allowed",
        .bad_scheme => "unsupported scheme",
        .metadata_endpoint => "cloud metadata / link-local endpoint blocked",
        .not_allowlisted => "host not in ZLBENCH_TARGET_ALLOWLIST",
    };
}

/// 允许的压测协议（与 cli 支持的方案一致）
fn schemeAllowed(scheme: []const u8) bool {
    const ok = [_][]const u8{ "http", "https", "ws", "wss", "grpc", "grpcs" };
    for (ok) |s| {
        if (std.ascii.eqlIgnoreCase(scheme, s)) return true;
    }
    return false;
}

fn defaultPort(scheme: []const u8) u16 {
    if (std.ascii.eqlIgnoreCase(scheme, "https") or
        std.ascii.eqlIgnoreCase(scheme, "wss") or
        std.ascii.eqlIgnoreCase(scheme, "grpcs")) return 443;
    return 80;
}

/// 解析 `scheme://[userinfo@]host[:port][/path]`。
/// 只做安全判定需要的最小子集；不追求 RFC 3986 完备（那是 cli.ParsedUrl 的职责）。
pub fn parseTarget(url: []const u8) ?Target {
    const sep = std.mem.indexOf(u8, url, "://") orelse return null;
    const scheme = std.mem.trim(u8, url[0..sep], " \t");
    if (scheme.len == 0) return null;

    const rest = url[sep + 3 ..];
    const auth_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    var authority = rest[0..auth_end];
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority = authority[at + 1 ..];
    if (authority.len == 0) return null;

    var host: []const u8 = authority;
    var port: u16 = defaultPort(scheme);

    if (authority[0] == '[') {
        // IPv6 字面量：[::1]:8080
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        host = authority[1..close];
        if (close + 1 < authority.len and authority[close + 1] == ':') {
            port = std.fmt.parseInt(u16, authority[close + 2 ..], 10) catch return null;
        }
    } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        // 只有一个冒号才当作端口分隔（多冒号是未加括号的 IPv6，无法安全判定）
        if (std.mem.indexOfScalar(u8, authority, ':') == colon) {
            host = authority[0..colon];
            port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return null;
        }
    }

    if (host.len == 0) return null;
    return .{ .scheme = scheme, .host = host, .port = port };
}

fn parseIpv4Literal(host: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, host, '.');
    var i: usize = 0;
    while (it.next()) |part| {
        if (i >= out.len or part.len == 0 or part.len > 3) return null;
        var value: u16 = 0;
        for (part) |ch| {
            if (ch < '0' or ch > '9') return null;
            value = value * 10 + (ch - '0');
            if (value > 255) return null;
        }
        out[i] = @intCast(value);
        i += 1;
    }
    if (i != out.len) return null;
    return out;
}

fn isLinkLocalOrMetadataV4(ip: [4]u8) bool {
    if (ip[0] == 169 and ip[1] == 254) return true;
    if (ip[0] == 100 and ip[1] == 100 and ip[2] == 100 and ip[3] == 200) return true;
    return false;
}

fn isMetadataOrLinkLocalV6(host: []const u8) bool {
    var raw = host;
    if (std.mem.startsWith(u8, raw, "[") and std.mem.endsWith(u8, raw, "]")) {
        raw = raw[1 .. raw.len - 1];
    }
    var zbuf: [64]u8 = undefined;
    if (raw.len == 0 or raw.len >= zbuf.len) return false;
    @memcpy(zbuf[0..raw.len], raw);
    zbuf[raw.len] = 0;
    var addr: c.in6_addr = undefined;
    if (c.inet_pton(c.AF_INET6, &zbuf, &addr) != 1) return false;
    const bytes: *const [16]u8 = @ptrCast(&addr);
    if (bytes[0] == 0xFE and (bytes[1] & 0xC0) == 0x80) return true;
    const aws_metadata = [_]u8{ 0xFD, 0x00, 0x0E, 0xC2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x02, 0x54 };
    if (std.mem.eql(u8, bytes, &aws_metadata)) return true;
    const v4_mapped = bytes[0] == 0 and bytes[1] == 0 and bytes[2] == 0 and bytes[3] == 0 and bytes[4] == 0 and
        bytes[5] == 0 and bytes[6] == 0 and bytes[7] == 0 and bytes[8] == 0 and bytes[9] == 0 and
        bytes[10] == 0xFF and bytes[11] == 0xFF;
    const v4_compatible = bytes[0] == 0 and bytes[1] == 0 and bytes[2] == 0 and bytes[3] == 0 and bytes[4] == 0 and
        bytes[5] == 0 and bytes[6] == 0 and bytes[7] == 0 and bytes[8] == 0 and bytes[9] == 0 and
        bytes[10] == 0 and bytes[11] == 0;
    if ((v4_mapped or v4_compatible) and isLinkLocalOrMetadataV4(.{ bytes[12], bytes[13], bytes[14], bytes[15] })) return true;
    const nat64 = bytes[0] == 0x00 and bytes[1] == 0x64 and bytes[2] == 0xFF and bytes[3] == 0x9B and
        bytes[4] == 0 and bytes[5] == 0 and bytes[6] == 0 and bytes[7] == 0 and
        bytes[8] == 0 and bytes[9] == 0 and bytes[10] == 0 and bytes[11] == 0;
    if (nat64 and isLinkLocalOrMetadataV4(.{ bytes[12], bytes[13], bytes[14], bytes[15] })) return true;
    return false;
}

/// 云元数据服务 / IPv4、IPv6 链路本地地址：SSRF 的首选目标，永远拒绝。
pub fn isMetadataOrLinkLocal(host: []const u8) bool {
    const canonical = std.mem.trimEnd(u8, host, ".");
    if (std.ascii.eqlIgnoreCase(canonical, "metadata.google.internal")) return true;
    if (std.ascii.eqlIgnoreCase(canonical, "metadata")) return true;
    var ipv4_raw = canonical;
    if (std.mem.startsWith(u8, ipv4_raw, "[") and std.mem.endsWith(u8, ipv4_raw, "]")) {
        ipv4_raw = ipv4_raw[1 .. ipv4_raw.len - 1];
    }
    if (parseIpv4Literal(ipv4_raw)) |ip| {
        if (isLinkLocalOrMetadataV4(ip)) return true;
    }
    return isMetadataOrLinkLocalV6(canonical);
}

fn hostMatches(entry: []const u8, host: []const u8) bool {
    if (std.mem.eql(u8, entry, "*")) return true;
    if (std.mem.endsWith(u8, entry, "*")) {
        return std.mem.startsWith(u8, host, entry[0 .. entry.len - 1]);
    }
    return std.ascii.eqlIgnoreCase(entry, host);
}

/// 白名单匹配。空白名单 = 未配置 = 只挡元数据（由 checkTarget 统一处理）。
pub fn allowlistAllows(allowlist: []const u8, host: []const u8, port: u16) bool {
    if (allowlist.len == 0) return true;
    var it = std.mem.splitScalar(u8, allowlist, ',');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " \t");
        if (entry.len == 0) continue;
        // host:port —— IPv6 用方括号形式时不做端口拆解（保守：按整串匹配主机）
        if (std.mem.indexOfScalar(u8, entry, ']') == null) {
            if (std.mem.lastIndexOfScalar(u8, entry, ':')) |colon| {
                if (std.mem.indexOfScalar(u8, entry, ':') == colon) {
                    const p = std.fmt.parseInt(u16, entry[colon + 1 ..], 10) catch 0;
                    if (p != 0 and p == port and hostMatches(entry[0..colon], host)) return true;
                    if (p != 0) continue;
                }
            }
        }
        if (hostMatches(entry, host)) return true;
    }
    return false;
}

pub fn checkTarget(url: []const u8, allowlist: []const u8) Verdict {
    const t = parseTarget(url) orelse return .bad_scheme;
    if (!schemeAllowed(t.scheme)) return .bad_scheme;
    if (isMetadataOrLinkLocal(t.host)) return .metadata_endpoint;
    if (!allowlistAllows(allowlist, t.host, t.port)) return .not_allowlisted;
    return .allowed;
}

pub fn envAllowlist() []const u8 {
    const raw = c.getenv("ZLBENCH_TARGET_ALLOWLIST") orelse return "";
    return std.mem.span(raw);
}

/// 绑定地址是否仅本机可达。空/hostname/0.0.0.0/:: 一律视为对外暴露（保守判定）。
/// 令牌比较必须是常量时间的：`std.mem.eql` 在首个不同字节处返回，
/// 逐字节爆破（先对齐前缀再暴力后缀）在本地网络里是可行的。
/// 这里固定把 max(len) 个字节全部过一遍，长度差异也折叠进结果而不是提前 return。
pub fn tokenEquals(expected: []const u8, provided: []const u8) bool {
    if (expected.len == 0) return false;
    var diff: usize = expected.len ^ provided.len;
    const n = @max(expected.len, provided.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const e: u8 = if (i < expected.len) expected[i] else 0;
        const p: u8 = if (i < provided.len) provided[i] else 0;
        diff |= e ^ p;
    }
    return diff == 0;
}

/// 绑定地址是否为全接口通配（空 / "::" / "0.0.0.0"）——对外暴露面判定用。
/// "0.0.0.0" 复用 parseIpv4Literal 做数值比较，不引入 IP 字面量与守卫例外。
pub fn isWildcardBind(host: []const u8) bool {
    if (host.len == 0) return true;
    if (std.mem.eql(u8, host, "::")) return true;
    const ip = parseIpv4Literal(host) orelse return false;
    return ip[0] == 0 and ip[1] == 0 and ip[2] == 0 and ip[3] == 0;
}

/// 未鉴权非回环绑定的显式旁路：ZLBENCH_INSECURE_UNAUTH_BIND=1。
/// 只接受精确 "1"，不解析任意 truthy 字符串，避免环境变量误值放行。
pub fn insecureBindOverride() bool {
    const raw = c.getenv("ZLBENCH_INSECURE_UNAUTH_BIND") orelse return false;
    return std.mem.eql(u8, std.mem.span(raw), "1");
}

pub fn isLoopbackBind(host: []const u8) bool {
    if (host.len == 0) return false;
    if (std.mem.eql(u8, host, "::1")) return true;
    if (std.mem.eql(u8, host, "[::1]")) return true;
    if (std.mem.eql(u8, host, "localhost")) return true;
    if (std.mem.startsWith(u8, host, "127.")) return true;
    return false;
}

test "parseTarget: 端口、IPv6、userinfo 与默认端口" {
    const a = parseTarget("http://10.0.0.1:8080/path").?;
    try std.testing.expectEqualStrings("http", a.scheme);
    try std.testing.expectEqualStrings("10.0.0.1", a.host);
    try std.testing.expectEqual(@as(u16, 8080), a.port);

    const b = parseTarget("https://example.com/x?y=1").?;
    try std.testing.expectEqual(@as(u16, 443), b.port);

    const c6 = parseTarget("http://[::1]:9091/").?;
    try std.testing.expectEqualStrings("::1", c6.host);
    try std.testing.expectEqual(@as(u16, 9091), c6.port);

    const u = parseTarget("http://user:pw@10.1.2.3:80/").?;
    try std.testing.expectEqualStrings("10.1.2.3", u.host);

    try std.testing.expectEqual(@as(?Target, null), parseTarget("not-a-url"));
    try std.testing.expectEqual(@as(?Target, null), parseTarget("http://host:abc/"));
}

test "checkTarget: 元数据地址永远拒绝，白名单按 host/端口/前缀收敛" {
    try std.testing.expectEqual(Verdict.metadata_endpoint, checkTarget("http://169.254.169.254/latest/meta-data/", ""));
    try std.testing.expectEqual(Verdict.metadata_endpoint, checkTarget("http://[fe80::1]:80/", ""));
    try std.testing.expectEqual(Verdict.allowed, checkTarget("http://127.0.0.1:8080/", ""));
    try std.testing.expectEqual(Verdict.bad_scheme, checkTarget("ftp://10.0.0.1/", "*"));
    // 白名单生效后：未登记主机被挡，登记主机放行
    try std.testing.expectEqual(Verdict.not_allowlisted, checkTarget("http://10.0.0.9:8080/", "10.0.0.1"));
    try std.testing.expectEqual(Verdict.allowed, checkTarget("http://10.0.0.9:8080/", "10.*"));
    // host:port 精确匹配：端口不同则不匹配
    try std.testing.expectEqual(Verdict.not_allowlisted, checkTarget("http://10.0.0.1:9090/", "10.0.0.1:8080"));
    try std.testing.expectEqual(Verdict.allowed, checkTarget("http://10.0.0.1:8080/", "10.0.0.1:8080, other"));
}

test "tokenEquals: 等值判定与长度无关" {
    try std.testing.expect(tokenEquals("s3cret", "s3cret"));
    try std.testing.expect(!tokenEquals("s3cret", "s3cres"));
    try std.testing.expect(!tokenEquals("s3cret", "s3cret-longer"));
    try std.testing.expect(!tokenEquals("s3cret", "s3cre"));
    try std.testing.expect(!tokenEquals("s3cret", ""));
    // 未配置令牌时任何输入都不得通过——否则等于把鉴权开关交给攻击者
    try std.testing.expect(!tokenEquals("", ""));
    try std.testing.expect(!tokenEquals("", "anything"));
}

test "isLoopbackBind: 只有显式回环才算安全" {
    try std.testing.expect(isLoopbackBind("127.0.0.1"));
    try std.testing.expect(isLoopbackBind("127.5.6.7"));
    try std.testing.expect(isLoopbackBind("::1"));
    try std.testing.expect(isLoopbackBind("localhost"));
    try std.testing.expect(!isLoopbackBind("0.0.0.0"));
    try std.testing.expect(!isLoopbackBind("::"));
    try std.testing.expect(!isLoopbackBind(""));
    try std.testing.expect(!isLoopbackBind("192.168.2.148"));
    try std.testing.expect(!isLoopbackBind("bench-node-1"));
}

test "checkTarget: canonicalized and mapped metadata endpoints are blocked" {
    try std.testing.expectEqual(Verdict.metadata_endpoint, checkTarget("http://[::ffff:169.254.169.254]/", ""));
    try std.testing.expectEqual(Verdict.metadata_endpoint, checkTarget("http://[::ffff:a9fe:a9fe]/", ""));
    try std.testing.expectEqual(Verdict.metadata_endpoint, checkTarget("http://[0:0:0:0:0:ffff:169.254.169.254]/", ""));
    try std.testing.expectEqual(Verdict.metadata_endpoint, checkTarget("http://metadata.google.internal./", ""));
    try std.testing.expectEqual(Verdict.metadata_endpoint, checkTarget("http://metadata./", ""));
    try std.testing.expectEqual(Verdict.metadata_endpoint, checkTarget("http://[fd00:ec2::254]/", ""));
}
