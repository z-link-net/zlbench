//! engine 层 C 绑定的单一来源。
//!
//! Zig 里每个 `@cImport` 块都会生成独立的 `cimport` 命名空间：即使 include 同一份头文件，
//! 两边同名的 opaque / struct 类型也**不互通**（`?*c.SSL_CTX` 无法接受另一个块产出的
//! `*c.SSL_CTX`）。engine 层的连接对象跨 http1/http2/http3/conn_fsm/worker 传递，因此
//! 这些 C 类型必须全部来自同一个 `@cImport` 块。
//!
//! 用法：各模块通过 `http1.c`（再导出）或 `@import("csys.zig").c` 取用，不要再自建块。

const std = @import("std");

pub const c = @cImport({
    @cInclude("sys/epoll.h");
    @cInclude("sys/socket.h");
    @cInclude("netinet/in.h");
    @cInclude("netinet/tcp.h");
    @cInclude("arpa/inet.h");
    @cInclude("fcntl.h");
    @cInclude("unistd.h");
    @cInclude("errno.h");
    @cInclude("openssl/ssl.h");
    @cInclude("openssl/err.h");
});

pub const ClientSslOptions = struct {
    verify_tls: bool = false,
    host: []const u8 = "",
    min_tls13: bool = false,
    session_cache_size: c_long = 0,
};

/// Create and configure a client-side OpenSSL SSL_CTX uniformly across engines.
/// Defaults to SSL_VERIFY_NONE for self-signed benchmark targets unless verify_tls is set.
pub fn createClientSslCtx(opts: ClientSslOptions) ?*c.SSL_CTX {
    const ctx = c.SSL_CTX_new(c.TLS_client_method()) orelse return null;
    if (opts.verify_tls) {
        _ = c.SSL_CTX_set_verify(ctx, c.SSL_VERIFY_PEER, null);
        _ = c.SSL_CTX_set_default_verify_paths(ctx);
        if (opts.host.len > 0) {
            if (c.SSL_CTX_get0_param(ctx)) |param| {
                _ = c.X509_VERIFY_PARAM_set1_host(param, opts.host.ptr, opts.host.len);
            }
        }
    } else {
        c.SSL_CTX_set_verify(ctx, c.SSL_VERIFY_NONE, null);
    }
    if (opts.min_tls13) {
        _ = c.SSL_CTX_set_min_proto_version(ctx, c.TLS1_3_VERSION);
    }
    if (opts.session_cache_size > 0) {
        _ = c.SSL_CTX_set_session_cache_mode(ctx, c.SSL_SESS_CACHE_CLIENT);
        _ = c.SSL_CTX_sess_set_cache_size(ctx, opts.session_cache_size);
    }
    return ctx;
}

pub fn createEpoll() !c_int {
    const fd = c.epoll_create1(0);
    if (fd < 0) return error.EpollCreateFailed;
    return fd;
}

pub fn addEpollEdge(epoll_fd: c_int, fd: c_int, tag: u64) !void {
    var ev = c.epoll_event{
        .events = c.EPOLLIN | c.EPOLLOUT | c.EPOLLET,
        .data = .{ .u64 = tag },
    };
    if (c.epoll_ctl(epoll_fd, c.EPOLL_CTL_ADD, fd, &ev) < 0) return error.EpollAddFailed;
}

test "csys: createClientSslCtx configures verify and session cache" {
    const ctx_noverify = createClientSslCtx(.{ .verify_tls = false }) orelse return error.SslCtxInitFailed;
    defer c.SSL_CTX_free(ctx_noverify);
    try std.testing.expectEqual(@as(c_int, c.SSL_VERIFY_NONE), c.SSL_CTX_get_verify_mode(ctx_noverify));

    const ctx_verify = createClientSslCtx(.{
        .verify_tls = true,
        .host = "example.com",
        .min_tls13 = true,
        .session_cache_size = 1024,
    }) orelse return error.SslCtxInitFailed;
    defer c.SSL_CTX_free(ctx_verify);
    try std.testing.expectEqual(@as(c_int, c.SSL_VERIFY_PEER), c.SSL_CTX_get_verify_mode(ctx_verify));
    try std.testing.expectEqual(@as(c_long, 1024), c.SSL_CTX_sess_get_cache_size(ctx_verify));
}
