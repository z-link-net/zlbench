//! 三个协议共用的连接生命周期原语：指数退避、非阻塞 TCP 建链、TLS 客户端握手。
//!
//! 从 engine/http1.zig、engine/http2.zig、engine/http3.zig 抽出的重复部分。这里一律用
//! anytype 接收连接对象（comptime 特化）：不引入虚表、不引入运行时间接调用，生成的机器码
//! 与各协议原地内联同名逻辑等价；字段名即契约，缺字段直接编译失败，不会静默走偏。
//!
//! 契约字段（各协议连接结构体只需具备用到的子集）：
//!   fd / state / id / host / bind_ip / target_addr / target_addr_len / ssl / ssl_ctx /
//!   hs_start_ns / hs_done / reconnect_attempts / next_retry_ns / last_activity_ns
//!
//! 有意不抽的两处：
//!   - maintain 的 expecting 谓词：三个协议的状态机拓扑不同（H1 看 in_flight、H2 看
//!     active_stream_count、H3 看 handshaking/active），强行统一会把差异塞进参数里，反而
//!     更难审阅；这里只共享「静默超时」这条与状态无关的判据。
//!   - in-flight 记账：H1 是 FIFO 环（sample_head 取模），H2/H3 是流槽位数组扫描，数据
//!     布局与守恒式都不同，各自留在 engine/http1/session.zig 与 engine/http2/slots.zig。

const std = @import("std");
const metrics = @import("../stats/metrics.zig");
const address = @import("../proto/address.zig");

// 与 http1/http2/http3 共用同一个 @cImport 命名空间，否则 opaque C 类型跨模块不兼容。
const c = @import("csys.zig").c;

// ============================================================================
// 指数退避
// ============================================================================

/// 退避基数 100ms，按失败次数指数左移，封顶 5s：既防重连风暴，又不会永久饿死连接。
pub const backoff_base_ns: u64 = 100_000_000;
pub const backoff_cap_ns: u64 = 5_000_000_000;
pub const backoff_max_shift: u32 = 6;

/// 第 attempts 次失败后的等待时长（attempts 从 1 起算）
pub fn backoffDelayNs(attempts: u32) u64 {
    const shift: u6 = @intCast(@min(attempts, backoff_max_shift));
    return @min(backoff_base_ns << shift, backoff_cap_ns);
}

/// 置退避态。cleanup 由调用方先做——各协议要清的东西不同（epoll 注销 / SSL 释放 / QUIC
/// 连接对象），保持显式可见比塞进通用函数里更好审。
pub fn armBackoff(self: anytype, now_ns: u64) void {
    self.reconnect_attempts += 1;
    self.next_retry_ns = now_ns + backoffDelayNs(self.reconnect_attempts);
    self.state = .backoff;
}

/// startConnect 入口的重连门。错误路径总是先 cleanup（state 变 .closed）再回到
/// startConnect，因此 .closed 即「这是重连」，必须先过退避。
/// 返回 true 表示本轮已被拦下（state 置为 .backoff），调用方应直接 return。
pub fn gateReconnect(self: anytype, now_ns: u64) bool {
    if (self.state != .closed) return false;
    self.reconnect_attempts += 1;
    self.next_retry_ns = now_ns + backoffDelayNs(self.reconnect_attempts);
    if (now_ns < self.next_retry_ns) {
        self.state = .backoff;
        return true;
    }
    return false;
}

/// 退避是否到期（maintain 周期检查）
pub fn backoffExpired(self: anytype, now_ns: u64) bool {
    return now_ns >= self.next_retry_ns;
}

/// 与状态无关的静默超时判据：曾经活动过，且距今超过 timeout_ns
pub fn isIdleTimeout(self: anytype, now_ns: u64, timeout_ns: u64) bool {
    return self.last_activity_ns != 0 and now_ns - self.last_activity_ns > timeout_ns;
}

/// 握手完成记账：只记一次（重复调用不再上报时延），并把退避计数清零回到正常态。
/// m 允许为空——HTTP/3 在驱动路径检测到握手完成时调用（`http3.zig`），metrics 可能尚未挂上。
pub fn noteHandshakeDone(self: anytype, m: ?*metrics.WorkerMetrics, now_ns: u64) void {
    if (self.hs_done) return;
    self.hs_done = true;
    self.reconnect_attempts = 0;
    if (m) |mm| mm.recordHandshakeAt(now_ns - self.hs_start_ns, now_ns);
}

// ============================================================================
// 非阻塞 TCP 建链
// ============================================================================

/// 建立非阻塞 SOCK_STREAM 并设置压测通用选项；返回 -1 表示 socket() 失败。
/// default_buf_size 由各协议给定（H1 512KB、H2 1MB）；连接对象上有 sock_buf_bytes
/// 且非 0 时（--sock-buf 指定）覆盖协议默认值。
pub fn openStreamSocket(self: anytype, default_buf_size: c_int) c_int {
    const sock = c.socket(self.target_addr.ss_family, c.SOCK_STREAM | c.SOCK_NONBLOCK, 0);
    if (sock < 0) return -1;

    const one: c_int = 1;
    _ = c.setsockopt(sock, c.IPPROTO_TCP, c.TCP_NODELAY, &one, @sizeOf(c_int));
    _ = c.setsockopt(sock, c.SOL_SOCKET, c.SO_REUSEADDR, &one, @sizeOf(c_int));
    const buf_size: c_int = if (@hasField(@TypeOf(self.*), "sock_buf_bytes") and self.sock_buf_bytes > 0)
        self.sock_buf_bytes
    else
        default_buf_size;
    _ = c.setsockopt(sock, c.SOL_SOCKET, c.SO_RCVBUF, &buf_size, @sizeOf(c_int));
    _ = c.setsockopt(sock, c.SOL_SOCKET, c.SO_SNDBUF, &buf_size, @sizeOf(c_int));
    // P3-14: TCP Fast Open——如果连接对象有 tcp_fast_open 字段且为 true，启用 TFO
    if (@hasField(@TypeOf(self.*), "tcp_fast_open") and self.tcp_fast_open) {
        _ = c.setsockopt(sock, c.IPPROTO_TCP, 29, &one, @sizeOf(c_int)); // TCP_FASTOPEN_CONNECT=29
    }

    if (self.bind_ip) |bip| {
        // IP_BIND_ADDRESS_NO_PORT (Linux 4.2+): 延迟本地短暂端口分配至 connect()，防止
        // 单 IP 高并发端口耗尽（仅 IPv4 语义）。系统头文件未导出该常量，取值为 24。
        if (self.target_addr.ss_family == c.AF_INET) {
            _ = c.setsockopt(sock, c.IPPROTO_IP, 24, &one, @sizeOf(c_int));
        }
        // 绑定地址族必须与目标一致，不一致时静默跳过绑定而不是绑错地址
        if (address.parseBindLiteral(bip)) |b| {
            if (b.sa.ss_family == self.target_addr.ss_family) {
                _ = c.bind(sock, @ptrCast(&b.sa), b.len);
            }
        }
    }
    return sock;
}

/// 常驻兴趣掩码：读+写+错误，EPOLLET。建链时一次挂上，之后请求/响应切换不再
/// epoll_ctl（每请求省 2 次系统调用）。ET 语义的前提是各协议 drive 循环读/写都
/// 处理到 EAGAIN 才返回——这一点本来就满足，否则旧的 MOD 重挂也会重复唤醒空转。
pub const resident_events: u32 = c.EPOLLIN | c.EPOLLOUT | c.EPOLLERR | c.EPOLLHUP | c.EPOLLET;

/// 按常驻掩码挂载（op 取 EPOLL_CTL_ADD / EPOLL_CTL_MOD）
pub fn armResident(self: anytype, epoll_fd: c_int, op: c_int) void {
    var ev = c.epoll_event{
        .events = resident_events,
        .data = .{ .u64 = @as(u64, @intCast(self.id)) },
    };
    _ = c.epoll_ctl(epoll_fd, op, self.fd, &ev);
}

pub const ConnectResult = enum {
    /// connect() 立即成功（环回常见），可直接进入 TCP 就绪处理
    immediate,
    /// EINPROGRESS 且已挂上 EPOLLOUT 兴趣，等待可写事件
    in_progress,
    /// 其它 errno，或 epoll_ctl 注册失败：调用方按连接错误处理并退避
    failed,
};

/// 发起非阻塞 connect。进入 in_progress 时 state 置 .connecting_tcp。
pub fn startTcpConnect(self: anytype, epoll_fd: c_int) ConnectResult {
    if (c.connect(self.fd, @ptrCast(&self.target_addr), self.target_addr_len) == 0) {
        // 立即成功（环回常见）：必须自己把 fd 挂进 epoll。旧实现直接返回、指望后续
        // 的 EPOLL_CTL_MOD 补挂——但 MOD 对未注册 fd 返回 ENOENT，连接会永久静默挂住。
        var ev_now = c.epoll_event{
            .events = resident_events,
            .data = .{ .u64 = @as(u64, @intCast(self.id)) },
        };
        if (c.epoll_ctl(epoll_fd, c.EPOLL_CTL_ADD, self.fd, &ev_now) < 0) return .failed;
        return .immediate;
    }
    if (std.c._errno().* != c.EINPROGRESS) return .failed;

    self.state = .connecting_tcp;
    var ev = c.epoll_event{
        .events = resident_events,
        .data = .{ .u64 = @as(u64, @intCast(self.id)) },
    };
    if (c.epoll_ctl(epoll_fd, c.EPOLL_CTL_ADD, self.fd, &ev) < 0) return .failed;
    return .in_progress;
}

// ============================================================================
// 每连接接收缓冲
// ============================================================================

/// 接收缓冲初始容量与上限：8KB 起按需倍增，64KB 封顶（与既有 fail-closed 判据一致）。
/// 内联 64KB 数组曾是 -c 2000 下 VmRSS 135MB 的主因（≈2000×68KB），而典型压测响应
/// 只有几百字节；改成堆上倍增后单连接常驻降到 1/8，大响应仍能涨到原上限。
pub const recv_buf_initial: usize = 8 * 1024;
pub const recv_buf_cap: usize = 64 * 1024;

/// 倍增缓冲并保留原内容；已到上限时原样返回，由调用方决定是否判为异常。
pub fn growBuf(allocator: std.mem.Allocator, cur: []u8, cap: usize) ![]u8 {
    if (cur.len >= cap) return cur;
    const target = @min(cur.len * 2, cap);
    return try allocator.realloc(cur, target);
}

// ============================================================================
// TLS 客户端握手
// ============================================================================

/// 创建客户端 SSL 对象、绑定 fd、可选 ALPN、设置 SNI（虚拟主机/CDN 必需；IP 时服务端忽略）。
/// ctx 由调用方给出并保证非空；alpn 为长度前缀编码的线格式，明文协议传 null。
pub fn setupClientSsl(self: anytype, ctx: anytype, alpn: ?[]const u8) void {
    self.ssl = c.SSL_new(ctx);
    _ = c.SSL_set_fd(self.ssl, self.fd);
    // HEAD 里传的是 comptime 字面量的 .len（隐式收窄）；改成切片参数后需显式 @intCast。
    if (alpn) |a| _ = c.SSL_set_alpn_protos(self.ssl, a.ptr, @intCast(a.len));
    _ = c.SSL_set_connect_state(self.ssl);
    if (self.host.len > 0) {
        var host_buf: [256]u8 = undefined;
        if (self.host.len < host_buf.len) {
            @memcpy(host_buf[0..self.host.len], self.host);
            host_buf[self.host.len] = 0;
            _ = c.SSL_set_tlsext_host_name(self.ssl, host_buf[0..self.host.len :0].ptr);
        }
    }
}

pub const TlsStep = enum {
    done,
    want_read,
    want_write,
    /// 非 WANT_* 错误：调用方需记连接错误、cleanup 并重新安排建链
    fatal,
};

/// 推进一次握手。不改 state、不做协议专属的后续动作（preface / 请求发送由各协议接）。
pub fn stepTlsHandshake(self: anytype) TlsStep {
    const ret = c.SSL_do_handshake(self.ssl);
    if (ret == 1) return .done;
    const err = c.SSL_get_error(self.ssl, ret);
    if (err == c.SSL_ERROR_WANT_READ) return .want_read;
    if (err == c.SSL_ERROR_WANT_WRITE) return .want_write;
    return .fatal;
}

/// 按握手缺的那一侧兴趣重新挂载 epoll（ET 模式，与建链期一致的 MOD 语义）
pub fn armTlsInterest(self: anytype, epoll_fd: c_int, want: TlsStep) void {
    const ev_mask: u32 = if (want == .want_read) (c.EPOLLIN | c.EPOLLET) else (c.EPOLLOUT | c.EPOLLET);
    var ev = c.epoll_event{
        .events = ev_mask | c.EPOLLERR | c.EPOLLHUP,
        .data = .{ .u64 = @as(u64, @intCast(self.id)) },
    };
    _ = c.epoll_ctl(epoll_fd, c.EPOLL_CTL_MOD, self.fd, &ev);
}

// ============================================================================
// 单元测试（纯算术与门控，无需真实套接字）
// ============================================================================

const TestState = enum { idle, connecting_tcp, backoff, closed };

const TestConn = struct {
    state: TestState = .idle,
    reconnect_attempts: u32 = 0,
    next_retry_ns: u64 = 0,
    last_activity_ns: u64 = 0,
    hs_done: bool = false,
    hs_start_ns: u64 = 0,
};

// 注意 attempts 语义：调用方是「先 attempts += 1，再按 attempts 算延迟」，
// 所以首次重连拿到的就是 200ms 而非 100ms —— 这是 HEAD 的既有行为，此处原样保留。
test "conn_fsm: conn_fsm backoff curve grows exponentially and clamps at 5s" {
    try std.testing.expectEqual(@as(u64, 100_000_000), backoffDelayNs(0));
    try std.testing.expectEqual(@as(u64, 200_000_000), backoffDelayNs(1));
    try std.testing.expectEqual(@as(u64, 400_000_000), backoffDelayNs(2));
    try std.testing.expectEqual(@as(u64, 3_200_000_000), backoffDelayNs(5));
    // 6 次以后不再翻倍，一律封顶 5s
    try std.testing.expectEqual(@as(u64, 5_000_000_000), backoffDelayNs(6));
    try std.testing.expectEqual(@as(u64, 5_000_000_000), backoffDelayNs(50));
}

test "conn_fsm: conn_fsm gateReconnect 只拦重连，非重连路径不留痕迹" {
    var t = TestConn{};
    try std.testing.expect(!gateReconnect(&t, 1_000));
    t.state = .connecting_tcp;
    try std.testing.expect(!gateReconnect(&t, 1_000));
    try std.testing.expectEqual(@as(u32, 0), t.reconnect_attempts);
    try std.testing.expectEqual(TestState.connecting_tcp, t.state);

    // .closed 视为重连：计数 +1、置退避、到点时间严格靠后
    t.state = .closed;
    try std.testing.expect(gateReconnect(&t, 1_000));
    try std.testing.expectEqual(TestState.backoff, t.state);
    try std.testing.expectEqual(@as(u32, 1), t.reconnect_attempts);
    try std.testing.expectEqual(@as(u64, 1_000 + 200_000_000), t.next_retry_ns);
    t.state = .closed;
    _ = gateReconnect(&t, 1_000);
    // 第二次失败翻倍到 400ms
    try std.testing.expectEqual(@as(u64, 1_000 + 400_000_000), t.next_retry_ns);
}

test "conn_fsm: conn_fsm backoffExpired 与 isIdleTimeout 判据" {
    const t = TestConn{ .next_retry_ns = 500, .last_activity_ns = 100 };
    try std.testing.expect(!backoffExpired(&t, 499));
    try std.testing.expect(backoffExpired(&t, 500));
    // 从未活动（0）不参与超时判定，避免刚建好的连接被立刻判死
    const fresh = TestConn{ .last_activity_ns = 0 };
    try std.testing.expect(!isIdleTimeout(&fresh, 10_000, 1_000));
    try std.testing.expect(!isIdleTimeout(&t, 700, 600));
    try std.testing.expect(isIdleTimeout(&t, 801, 600));
}

test "conn_fsm: conn_fsm growBuf 倍增到上限后不再增长" {
    var buf = try std.testing.allocator.alloc(u8, recv_buf_initial);
    defer std.testing.allocator.free(buf);
    @memset(buf, 'a');
    buf = try growBuf(std.testing.allocator, buf, recv_buf_cap);
    try std.testing.expectEqual(@as(usize, 16 * 1024), buf.len);
    // 增长不得丢内容
    try std.testing.expectEqual(@as(u8, 'a'), buf[0]);
    try std.testing.expectEqual(@as(u8, 'a'), buf[recv_buf_initial - 1]);
    while (buf.len < recv_buf_cap) buf = try growBuf(std.testing.allocator, buf, recv_buf_cap);
    try std.testing.expectEqual(recv_buf_cap, buf.len);
    // 到顶后原样返回同一块内存
    const again = try growBuf(std.testing.allocator, buf, recv_buf_cap);
    try std.testing.expectEqual(buf.ptr, again.ptr);
}

test "conn_fsm: conn_fsm noteHandshakeDone 只记账一次且清零退避计数" {
    var t = TestConn{ .hs_done = false, .hs_start_ns = 10, .reconnect_attempts = 4 };
    noteHandshakeDone(&t, null, 20);
    try std.testing.expect(t.hs_done);
    try std.testing.expectEqual(@as(u32, 0), t.reconnect_attempts);
    // 第二次不得重复记账：退避计数保持调用方给的值
    t.reconnect_attempts = 3;
    noteHandshakeDone(&t, null, 30);
    try std.testing.expectEqual(@as(u32, 3), t.reconnect_attempts);
}
