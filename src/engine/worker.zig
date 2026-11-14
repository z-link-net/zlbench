const std = @import("std");
pub const metrics = @import("../stats/metrics.zig");
pub const cli = @import("../cli.zig");
pub const time = @import("../stats/time.zig");
pub const http1 = @import("http1.zig");
pub const http2 = @import("http2.zig");
pub const http3 = @import("http3.zig");
const swallowed = @import("../swallowed.zig");

pub const c = http1.c;

pub const Worker = struct {
    worker_id: usize,
    epoll_fd: c_int,
    config: cli.Config,
    metrics: metrics.WorkerMetrics = .{},
    progress_completed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    progress_errors: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    progress_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    http1_conns: ?[]http1.Http1Conn = null,
    http2_conns: ?[]http2.Http2Conn = null,
    http3_conns: ?[]http3.Http3Conn = null,
    ssl_ctx: ?*c.SSL_CTX = null,
    allocator: std.mem.Allocator,
    timeout_ns: u64 = 0,
    last_scan_ns: u64 = 0,
    /// 进度原子量的最近发布时间：原实现每轮 epoll_wait 后都发一次（3 次 release 原子写），
    /// 空转与高 QPS 下都是纯开销；现在 ≥20ms 一次，收尾强制 flush。
    last_publish_ns: u64 = 0,
    /// P3-2: 监控循环取区间分位用的直方图快照槽；null = 本次运行没开区间采样。
    snapshot: ?*metrics.HistogramSnapshot = null,
    /// 快照发布间隔（纳秒）。0 表示沿用进度发布节流（20ms）。
    snapshot_interval_ns: u64 = 0,
    last_snapshot_ns: u64 = 0,

    /// --sock-buf <KB> 换算成字节；0 表示沿用协议默认值
    fn sockBufBytes(config: cli.Config) c_int {
        if (config.sock_buf_kb == 0) return 0;
        return @intCast(@min(config.sock_buf_kb, 1024 * 1024) * 1024);
    }

    pub fn selectBindIp(bip_opt: ?[]const u8, index: usize) ?[]const u8 {
        const bip = bip_opt orelse return null;
        if (std.mem.indexOfScalar(u8, bip, ',') == null) return bip;
        var iter = std.mem.splitScalar(u8, bip, ',');
        var count: usize = 0;
        while (iter.next()) |item| {
            const trimmed = std.mem.trim(u8, item, " \t\r\n");
            if (trimmed.len > 0) count += 1;
        }
        if (count == 0) return bip;
        const target_idx = index % count;
        iter = std.mem.splitScalar(u8, bip, ',');
        var cur: usize = 0;
        while (iter.next()) |item| {
            const trimmed = std.mem.trim(u8, item, " \t\r\n");
            if (trimmed.len > 0) {
                if (cur == target_idx) return trimmed;
                cur += 1;
            }
        }
        return bip;
    }

    pub fn init(allocator: std.mem.Allocator, worker_id: usize, conns_for_this_worker: usize, config: cli.Config) !*Worker {
        const ep_fd = c.epoll_create1(0);
        if (ep_fd < 0) return error.EpollCreateFailed;

        const w = try allocator.create(Worker);
        w.* = Worker{
            .worker_id = worker_id,
            .epoll_fd = ep_fd,
            .config = config,
            .allocator = allocator,
        };

        // 令牌桶限速：总 QPS 在各 Worker 间均分
        if (config.rate_limit > 0) {
            const per_worker = @as(f64, @floatFromInt(config.rate_limit)) / @as(f64, @floatFromInt(config.threads));
            w.metrics.rate_limit_per_worker = per_worker;
            // Fractional phase credit staggers first dispatches across workers.
            // It is always below one request, so it cannot send at time zero.
            w.metrics.rate_tokens = @as(f64, @floatFromInt(config.threads - worker_id - 1)) /
                @as(f64, @floatFromInt(config.threads));
        }
        // 连接级超时阈值（纳秒）
        w.timeout_ns = @intFromFloat(config.timeout_s * 1_000_000_000.0);

        // 如果是 TLS 连接 (HTTP/1 或 HTTP/2)，初始化 OpenSSL CTX
        if (config.url.is_tls and config.proto != .h3) {
            const method = c.TLS_client_method();
            const ctx = c.SSL_CTX_new(method);
            if (ctx == null) return error.SslCtxInitFailed;
            // M1: 默认不校验证书（压测常针对自签名测试端点）；--verify-tls 时启用
            // 链校验 + 系统根证书 + 主机名匹配（对由此 ctx 派生的所有连接生效）
            if (config.verify_tls) {
                _ = c.SSL_CTX_set_verify(ctx, c.SSL_VERIFY_PEER, null);
                _ = c.SSL_CTX_set_default_verify_paths(ctx);
                if (c.SSL_CTX_get0_param(ctx)) |param| {
                    _ = c.X509_VERIFY_PARAM_set1_host(param, config.url.host.ptr, config.url.host.len);
                }
            } else {
                c.SSL_CTX_set_verify(ctx, c.SSL_VERIFY_NONE, null);
            }
            _ = c.SSL_CTX_set_min_proto_version(ctx, c.TLS1_3_VERSION);
            // 启用客户端会话缓存：每个连接独立 SSL*，OpenSSL 内部缓存保持 ticket
            _ = c.SSL_CTX_set_session_cache_mode(ctx, c.SSL_SESS_CACHE_CLIENT);
            _ = c.SSL_CTX_sess_set_cache_size(ctx, 1024);
            w.ssl_ctx = ctx;
        }

        if (config.proto == .h3) {
            w.http3_conns = try allocator.alloc(http3.Http3Conn, conns_for_this_worker);
            for (0..conns_for_this_worker) |i| {
                const conn_bind_ip = selectBindIp(config.bind_ip, worker_id * conns_for_this_worker + i);
                w.http3_conns.?[i] = try http3.Http3Conn.init(
                    allocator,
                    i,
                    config.target_ip,
                    config.url.port,
                    conn_bind_ip,
                    config.url.path,
                    config.url.host,
                    config.streams,
                    config.method,
                    config.headers,
                    config.data,
                );
                w.http3_conns.?[i].sock_buf_bytes = sockBufBytes(config);
                w.http3_conns.?[i].verify_tls = config.verify_tls;
            }
        } else if (config.proto == .h2) {
            w.http2_conns = try allocator.alloc(http2.Http2Conn, conns_for_this_worker);
            for (0..conns_for_this_worker) |i| {
                const conn_bind_ip = selectBindIp(config.bind_ip, worker_id * conns_for_this_worker + i);
                w.http2_conns.?[i] = try http2.Http2Conn.init(
                    allocator,
                    i,
                    config.target_ip,
                    config.url.port,
                    conn_bind_ip,
                    w.ssl_ctx,
                    config.url.path,
                    config.url.host,
                    config.streams,
                    config.method,
                    config.headers,
                    config.data,
                );
                w.http2_conns.?[i].sock_buf_bytes = sockBufBytes(config);
            }
        } else {
            w.http1_conns = try allocator.alloc(http1.Http1Conn, conns_for_this_worker);
            for (0..conns_for_this_worker) |i| {
                const conn_bind_ip = selectBindIp(config.bind_ip, worker_id * conns_for_this_worker + i);
                w.http1_conns.?[i] = try http1.Http1Conn.init(
                    allocator,
                    i,
                    config.target_ip,
                    config.url.port,
                    conn_bind_ip,
                    config.url.is_tls,
                    w.ssl_ctx,
                    config.url.path,
                    config.url.host,
                    config.pipeline,
                    config.method,
                    config.headers,
                    config.data,
                );
                w.http1_conns.?[i].sock_buf_bytes = sockBufBytes(config);
            }
        }

        return w;
    }

    pub fn deinit(self: *Worker) void {
        if (self.http3_conns) |conns| {
            for (conns) |*conn| {
                conn.cleanup(self.epoll_fd);
                conn.deinit();
            }
            self.allocator.free(conns);
        }
        if (self.http2_conns) |conns| {
            for (conns) |*conn| {
                conn.cleanupWithReason(self.epoll_fd, .worker_shutdown);
                conn.deinit();
            }
            self.allocator.free(conns);
        }
        if (self.http1_conns) |conns| {
            for (conns) |*conn| {
                conn.deinit();
            }
            self.allocator.free(conns);
        }
        if (self.ssl_ctx) |ctx| {
            c.SSL_CTX_free(ctx);
        }
        _ = c.close(self.epoll_fd);
        self.allocator.destroy(self);
    }

    pub fn bindCpuCore(self: *Worker) void {
        const cpu_count = std.Thread.getCpuCount() catch 1;
        if (cpu_count <= 1) return;
        const target_cpu = (self.worker_id + self.config.cpu_offset) % cpu_count;

        var cpuset: std.os.linux.cpu_set_t = std.mem.zeroes(std.os.linux.cpu_set_t);
        const bits_per_word = @sizeOf(usize) * 8;
        const word_idx = (target_cpu % 1024) / bits_per_word;
        const bit_idx = (target_cpu % 1024) % bits_per_word;
        cpuset[word_idx] |= (@as(usize, 1) << @truncate(bit_idx));

        _ = std.os.linux.sched_setaffinity(0, &cpuset) catch { swallowed.note(.sched_setaffinity); };
    }

    pub fn run(
        self: *Worker,
        stop: *std.atomic.Value(bool),
        measurement_active: *std.atomic.Value(bool),
        measurement_start_ns: *std.atomic.Value(u64),
        measurement_end_ns: *std.atomic.Value(u64),
    ) void {
        self.bindCpuCore();

        if (self.http3_conns) |conns| {
            for (conns) |*conn| {
                conn.startConnect(self.epoll_fd, &self.metrics) catch {
                    self.metrics.recordConnectErrorAt(time.nanoTimestamp());
                };
            }
        } else if (self.http2_conns) |conns| {
            for (conns) |*conn| {
                conn.startConnect(self.epoll_fd, &self.metrics) catch {
                    self.metrics.recordConnectErrorAt(time.nanoTimestamp());
                };
            }
        } else if (self.http1_conns) |conns| {
            for (conns) |*conn| {
                conn.startConnect(self.epoll_fd, &self.metrics) catch {
                    self.metrics.recordConnectErrorAt(time.nanoTimestamp());
                };
            }
        }

        var events: [256]c.epoll_event = undefined;
        var idle_streak: u32 = 0;

        while (!stop.load(.acquire)) {
            if (measurement_active.load(.acquire)) {
                if (!self.metrics.measurement_active) self.metrics.beginMeasurement(
                    measurement_start_ns.load(.acquire),
                    measurement_end_ns.load(.acquire),
                );
            } else {
                self.metrics.measurement_active = false;
            }
            if (self.metrics.measurement_active and self.metrics.measurement_end_ns != 0 and time.nanoTimestamp() >= self.metrics.measurement_end_ns) {
                const drain_deadline = self.metrics.measurement_end_ns +| @min(self.timeout_ns, 5_000_000_000);
                if (time.nanoTimestamp() >= drain_deadline or self.measuredInflight() == 0) break;
            }
            const rate_limited = self.metrics.rate_limit_per_worker > 0;
            const any_awaiting = self.metrics.awaiting_rate_count > 0;
            const is_draining = self.metrics.measurement_end_ns != 0 and time.nanoTimestamp() >= self.metrics.measurement_end_ns;
            const timeout: c_int = blk: {
                if (rate_limited and any_awaiting) break :blk 1;
                if (is_draining and self.measuredInflight() > 0) break :blk 1;
                if (self.http3_conns) |conns| {
                    // QUIC 定时器驱动：epoll 超时取最近到期时间，避免空闲 1ms 空转
                    var min_expiry_ns: u64 = std.math.maxInt(u64);
                    var has_timer = false;
                    for (conns) |*conn| {
                        if (conn.conn) |cn| {
                            const e = http3.c.ngtcp2_conn_get_expiry(cn);
                            if (e < min_expiry_ns) min_expiry_ns = e;
                            has_timer = true;
                        }
                    }
                    if (has_timer) {
                        const now_ns = time.nanoTimestamp();
                        const until_ms = if (min_expiry_ns > now_ns) (min_expiry_ns - now_ns) / 1_000_000 else 0;
                        const clamped = @min(@as(u64, 100), @max(@as(u64, 1), until_ms));
                        break :blk @intCast(clamped);
                    }
                    if (idle_streak > 5) break :blk 50;
                    break :blk 10;
                }
                if (idle_streak > 5) break :blk 50;
                break :blk 10;
            };

            const n = c.epoll_wait(self.epoll_fd, &events, events.len, timeout);
            if (n < 0) {
                const err = std.c._errno().*;
                if (err == c.EINTR) continue;
                if (self.metrics.isMeasurementOpenAt(time.nanoTimestamp())) self.metrics.recordReadWriteErrorAt(time.nanoTimestamp());
                break;
            }

            if (n == 0) {
                idle_streak += 1;
            } else {
                idle_streak = 0;
            }

            for (0..@intCast(n)) |i| {
                const ev = events[i];
                const conn_id = ev.data.u64;
                if (self.http3_conns) |conns| {
                    if (conn_id < conns.len) {
                        conns[conn_id].handleEvent(self.epoll_fd, ev.events, &self.metrics) catch {
                            self.metrics.recordReadWriteErrorAt(time.nanoTimestamp());
                        };
                    }
                } else if (self.http2_conns) |conns| {
                    if (conn_id < conns.len) {
                        conns[conn_id].handleEvent(self.epoll_fd, ev.events, &self.metrics) catch {
                            self.metrics.recordReadWriteErrorAt(time.nanoTimestamp());
                        };
                    }
                } else if (self.http1_conns) |conns| {
                    if (conn_id < conns.len) {
                        conns[conn_id].handleEvent(self.epoll_fd, ev.events, &self.metrics) catch {
                            self.metrics.recordReadWriteErrorAt(time.nanoTimestamp());
                        };
                    }
                }
            }

            // 空闲且存在限速挂起连接：主动 retry（ET epoll 不会重复投递，需 Worker 自驱动）
            if (n == 0 and any_awaiting) {
                self.tickAwaitingConns();
            }

            // H3 状态驱动：ET 模式下 UDP 的 EPOLLOUT 不会重复触发，
            // 当处于 active 且在途流数未达到上限时，主动补充新流；
            // 无论在途流数多少，当有流容量或定时器到期时调用 driveSend；
            // 握手阶段继续重试 driveSend 驱动握手完成
            if (self.http3_conns) |conns| {
                const now_h3 = time.nanoTimestamp();
                for (conns) |*conn| {
                    if (conn.state == .active) {
                        // 只按 active_stream_count 判断会漏掉"槽位已满但请求字节没写完"
                        // 的续传，那种流会永远挂住；resume_pending 由 fillStreams 维护。
                        const needs_fill = conn.active_stream_count < conn.max_streams or conn.resume_pending > 0;
                        const timer_expired = conn.isExpiryDue(now_h3);
                        if (needs_fill) {
                            conn.fillStreams(&self.metrics);
                        }
                        if (needs_fill or timer_expired or conn.pending_count > 0 or (is_draining and conn.active_stream_count > 0)) {
                            conn.driveSend(self.epoll_fd, &self.metrics) catch { swallowed.note(.worker_drive); };
                        }
                    } else if (conn.state == .handshaking) {
                        conn.driveSend(self.epoll_fd, &self.metrics) catch { swallowed.note(.worker_drive); };
                    }
                }
            }

            // 周期性维护（~10Hz）：连接超时检测 + 退避到期重连
            const now = time.nanoTimestamp();
            if (now - self.last_scan_ns >= 100_000_000) {
                self.last_scan_ns = now;
                self.maintainConns(now);
            }
            self.publishProgressThrottled(now);
        }
        if (measurement_active.load(.acquire) and !self.metrics.measurement_active) self.metrics.beginMeasurement(
            measurement_start_ns.load(.acquire),
            measurement_end_ns.load(.acquire),
        );
        self.abortMeasuredRequestsAtStop();
        self.publishProgress();
        // 收尾必须补发一次快照，否则监控循环最后一次差值会漏掉尾段请求
        self.publishSnapshot(0);
    }

    fn publishProgress(self: *Worker) void {
        self.progress_completed.store(self.metrics.requests_completed, .release);
        self.progress_errors.store(self.metrics.totalErrors(), .release);
        self.progress_bytes.store(self.metrics.bytes_received, .release);
        self.last_publish_ns = time.nanoTimestamp();
    }

    /// 节流版发布：采样器只要 ≥20ms 粒度，没必要每次唤醒都写三个原子量。
    fn publishProgressThrottled(self: *Worker, now_ns: u64) void {
        if (now_ns - self.last_publish_ns < 20_000_000) return;
        self.publishProgress();
        self.publishSnapshot(now_ns);
    }

    /// 把累积延迟直方图整块拷进快照槽（12KB memcpy）。
    /// `now_ns == 0` 表示收尾强制发布；节流到 `snapshot_interval_ns`
    /// 是为了让「每秒一次的分位采样」不必付出 50Hz 的拷贝成本。
    fn publishSnapshot(self: *Worker, now_ns: u64) void {
        const snap = self.snapshot orelse return;
        if (now_ns != 0 and self.snapshot_interval_ns > 0 and
            now_ns -| self.last_snapshot_ns < self.snapshot_interval_ns) return;
        snap.publish(&self.metrics.latency);
        self.last_snapshot_ns = if (now_ns != 0) now_ns else time.nanoTimestamp();
    }

    fn abortMeasuredRequestsAtStop(self: *Worker) void {
        if (self.http1_conns) |conns| {
            for (conns) |*conn| {
                for (0..conn.sample_count) |offset| {
                    const sample = conn.request_samples[(conn.sample_head + offset) % conn.request_samples.len];
                    if (sample.measured) self.metrics.requests_aborted_at_stop += 1;
                }
                conn.in_flight = 0;
                conn.sample_head = 0;
                conn.sample_count = 0;
            }
        } else if (self.http2_conns) |conns| {
            for (conns) |*conn| {
                for (conn.stream_slots) |*slot| {
                    if (slot.active and slot.measured) self.metrics.requests_aborted_at_stop += 1;
                    slot.active = false;
                    slot.measured = false;
                }
                conn.active_stream_count = 0;
            }
        } else if (self.http3_conns) |conns| {
            for (conns) |*conn| {
                for (conn.stream_slots) |*slot| {
                    if (slot.active and slot.measured) self.metrics.requests_aborted_at_stop += 1;
                    slot.active = false;
                    slot.measured = false;
                }
                conn.active_stream_count = 0;
            }
        }
    }

    fn measuredInflight(self: *const Worker) u64 {
        const terminal = self.metrics.requests_completed + self.metrics.requests_failed +
            self.metrics.requests_drained_completed + self.metrics.requests_drained_failed +
            self.metrics.requests_aborted_at_stop;
        return self.metrics.requests_sent -| terminal;
    }

    fn tickAwaitingConns(self: *Worker) void {
        if (self.http3_conns) |conns| {
            for (conns) |*conn| conn.tick(self.epoll_fd, &self.metrics);
        } else if (self.http2_conns) |conns| {
            for (conns) |*conn| conn.tick(self.epoll_fd, &self.metrics);
        } else if (self.http1_conns) |conns| {
            for (conns) |*conn| conn.tick(self.epoll_fd, &self.metrics);
        }
    }

    fn maintainConns(self: *Worker, now: u64) void {
        if (self.http3_conns) |conns| {
            for (conns) |*conn| conn.maintain(self.epoll_fd, &self.metrics, now, self.timeout_ns);
        } else if (self.http2_conns) |conns| {
            for (conns) |*conn| conn.maintain(self.epoll_fd, &self.metrics, now, self.timeout_ns);
        } else if (self.http1_conns) |conns| {
            for (conns) |*conn| conn.maintain(self.epoll_fd, &self.metrics, now, self.timeout_ns);
        }
    }
};

test "worker: unexpected epoll exit is reported as a measured generator error" {
    var w = Worker{
        .worker_id = 0,
        .epoll_fd = -1,
        .config = undefined,
        .allocator = std.testing.allocator,
    };
    var stop = std.atomic.Value(bool).init(false);
    var measurement_active = std.atomic.Value(bool).init(true);
    var start_ns = std.atomic.Value(u64).init(1);
    var end_ns = std.atomic.Value(u64).init(0);
    w.run(&stop, &measurement_active, &start_ns, &end_ns);
    try std.testing.expectEqual(@as(u64, 1), w.metrics.errors_read_write);
}

test "worker: selectBindIp single ip and multi-ip list round robin" {
    // 单 IP
    try std.testing.expectEqualStrings("10.0.0.1", Worker.selectBindIp("10.0.0.1", 0).?);
    try std.testing.expectEqualStrings("10.0.0.1", Worker.selectBindIp("10.0.0.1", 5).?);

    // 多 IP 列表
    const ip_list = "192.168.1.10, 192.168.1.11, 192.168.1.12";
    try std.testing.expectEqualStrings("192.168.1.10", Worker.selectBindIp(ip_list, 0).?);
    try std.testing.expectEqualStrings("192.168.1.11", Worker.selectBindIp(ip_list, 1).?);
    try std.testing.expectEqualStrings("192.168.1.12", Worker.selectBindIp(ip_list, 2).?);
    try std.testing.expectEqualStrings("192.168.1.10", Worker.selectBindIp(ip_list, 3).?);
    try std.testing.expectEqualStrings("192.168.1.11", Worker.selectBindIp(ip_list, 4).?);
}
