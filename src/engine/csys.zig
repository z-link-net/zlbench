//! engine 层 C 绑定的单一来源。
//!
//! Zig 里每个 `@cImport` 块都会生成独立的 `cimport` 命名空间：即使 include 同一份头文件，
//! 两边同名的 opaque / struct 类型也**不互通**（`?*c.SSL_CTX` 无法接受另一个块产出的
//! `*c.SSL_CTX`）。engine 层的连接对象跨 http1/http2/http3/conn_fsm/worker 传递，因此
//! 这些 C 类型必须全部来自同一个 `@cImport` 块。
//!
//! 用法：各模块通过 `http1.c`（再导出）或 `@import("csys.zig").c` 取用，不要再自建块。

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
