//! 压测 worker 事件循环：多协议定时派发、发送与回收。
const std = @import("std");
pub const metrics = @import("../stats/metrics.zig");
pub const cli = @import("../cli.zig");
pub const time = @import("../stats/time.zig");
pub const http1 = @import("http1.zig");
pub const http2 = @import("http2.zig");
pub const http3 = @import("http3.zig");
const swallowed = @import("../swallowed.zig");
const affinity = @import("../stats/affinity.zig");

pub const c = http1.c;

fn noteExpiry(nearest: *?u64, expiry: ?u64) void {
    const at = expiry orelse return;
    nearest.* = if (nearest.*) |prior| @min(prior, at) else at;
}

fn ratePollTimeout(now: u64, token_ns: u64, quic_ns: ?u64, cutoff_ns: u64) c_int {
    var deadline = token_ns;
    if (quic_ns) |expiry| deadline = @min(deadline, expiry);
    if (cutoff_ns != 0) deadline = @min(deadline, cutoff_ns);
    const wait_ns = @min(deadline -| now, 100 * std.time.ns_per_ms);
    return @intCast(@max(1, (wait_ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms));
}

fn tickAwaitingConnections(conns: anytype, epoll_fd: c_int, m: *metrics.WorkerMetrics, cursor: *usize) void {
    if (conns.len == 0) return;
    const start = cursor.* % conns.len;
    var i: usize = 0;
    while (i < conns.len) : (i += 1) {
        const idx = (start + i) % conns.len;
        const conn = &conns[idx];
        if (!conn.awaiting_rate) continue;
        conn.tick(epoll_fd, m);
        if (!conn.awaiting_rate) {
            cursor.* = (idx + 1) % conns.len;
        } else if (m.rate_limit_per_worker > 0 and m.rate_tokens < 1.0) {
            cursor.* = idx;
            break;
        }
    }
}

fn shouldTickAwaiting(n: c_int, rate_limited: bool, awaiting_count: u64, rate_tokens: f64) bool {
    if (awaiting_count == 0) return false;
    if (n == 0) return true;
    return rate_limited and rate_tokens >= 1.0;
}

const CpuReading = struct {
    wall_ns: u64,
    cpu_ns: u64,

    fn finish(self: CpuReading, out: *metrics.GeneratorMetrics, now: u64, worker_id: usize) void {
        const cpu_ns = time.threadCpuNs();
        if (self.cpu_ns == 0 or self.wall_ns == 0 or cpu_ns < self.cpu_ns or now <= self.wall_ns) return;
        const delta = cpu_ns - self.cpu_ns;
        const wall_ns: f64 = @floatFromInt(now - self.wall_ns);
        out.cpu_sampled_workers = 1;
        out.worker_cpu_sum_ns = delta;
        out.worker_cpu_max_pct = 100.0 * @as(f64, @floatFromInt(delta)) / wall_ns;
        out.busiest_worker_id = worker_id;
        out.busiest_worker_window_s = wall_ns / std.time.ns_per_s;
    }
};

pub const Worker = struct {
    worker_id: usize,
    pinned_cpu: ?u16 = null,
    epoll_fd: c_int,
    config: cli.Config,
    metrics: metrics.WorkerMetrics = .{},
    progress_completed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    progress_errors: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    progress_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    progress_success: std.atomic.Value(u64) = .init(0),
    progress_non_2xx: std.atomic.Value(u64) = .init(0),
    progress_failed: std.atomic.Value(u64) = .init(0),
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
    /// 监控循环取区间分位用的直方图快照槽；null = 本次运行没开区间采样（P3-2）。
    snapshot: ?*metrics.HistogramSnapshot = null,
    /// 快照发布间隔（纳秒）。0 表示沿用进度发布节流（20ms）。
    snapshot_interval_ns: u64 = 0,
    last_snapshot_ns: u64 = 0,
    /// 限速挂起连接轮转游标：避免每次从连接 0 重扫导致高索引连接被饿死。
    awaiting_cursor: usize = 0,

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
        errdefer _ = c.close(ep_fd);

        const w = try allocator.create(Worker);
        errdefer allocator.destroy(w);
        w.* = Worker{
            .worker_id = worker_id,
            .epoll_fd = ep_fd,
            .config = config,
            .allocator = allocator,
        };
        errdefer if (w.ssl_ctx) |ctx| c.SSL_CTX_free(ctx);

        // 令牌桶限速：总 QPS 在各 Worker 间均分
        if (config.rate_limit > 0) {
            const per_worker = @as(f64, @floatFromInt(config.rate_limit)) / @as(f64, @floatFromInt(config.threads));
            w.metrics.rate_limit_per_worker = per_worker;
            if (config.proto == .h3 and per_worker <= 100) {
                // 预留 2 毫秒的定时器取整与唤醒延迟。
                // 令牌桶仍至多容纳一个完整请求。
                w.metrics.rate_refill_slack = per_worker * 0.002;
            }
            // 分数相位额度让各 worker 的首次派发错开。
            // 它始终小于一个请求，因此不会在零时刻发送。
            w.metrics.rate_tokens = @as(f64, @floatFromInt(config.threads - worker_id - 1)) /
                @as(f64, @floatFromInt(config.threads));
        }
        // 连接级超时阈值（纳秒）
        w.timeout_ns = @intFromFloat(config.timeout_s * 1_000_000_000.0);

        // 如果是 TLS 连接 (HTTP/1 或 HTTP/2)，初始化 OpenSSL CTX
        if (config.url.is_tls and config.proto != .h3) {
            w.ssl_ctx = @import("csys.zig").createClientSslCtx(.{
                .verify_tls = config.verify_tls,
                .host = config.url.host,
                .min_tls13 = true,
                .session_cache_size = 1024,
            }) orelse return error.SslCtxInitFailed;
        }

        if (config.proto == .h3) {
            const conns = try allocator.alloc(http3.Http3Conn, conns_for_this_worker);
            errdefer allocator.free(conns);
            var initialized: usize = 0;
            errdefer for (conns[0..initialized]) |*conn| conn.deinit();
            for (conns, 0..) |*conn, i| {
                const conn_bind_ip = selectBindIp(config.bind_ip, worker_id * conns_for_this_worker + i);
                conn.* = try http3.Http3Conn.init(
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
                initialized += 1;
                conn.sock_buf_bytes = sockBufBytes(config);
                conn.verify_tls = config.verify_tls;
                conn.ca_file = config.ca_file;
                conn.allow_mldsa = config.allow_mldsa;
                conn.crl_file = config.crl_file;
            }
            w.http3_conns = conns;
        } else if (config.proto == .h2) {
            const conns = try allocator.alloc(http2.Http2Conn, conns_for_this_worker);
            errdefer allocator.free(conns);
            var initialized: usize = 0;
            errdefer for (conns[0..initialized]) |*conn| conn.deinit();
            for (conns, 0..) |*conn, i| {
                const conn_bind_ip = selectBindIp(config.bind_ip, worker_id * conns_for_this_worker + i);
                conn.* = try http2.Http2Conn.init(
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
                initialized += 1;
                conn.sock_buf_bytes = sockBufBytes(config);
            }
            w.http2_conns = conns;
        } else {
            const conns = try allocator.alloc(http1.Http1Conn, conns_for_this_worker);
            errdefer allocator.free(conns);
            var initialized: usize = 0;
            errdefer for (conns[0..initialized]) |*conn| conn.deinit();
            for (conns, 0..) |*conn, i| {
                const conn_bind_ip = selectBindIp(config.bind_ip, worker_id * conns_for_this_worker + i);
                conn.* = try http1.Http1Conn.init(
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
                conn.worker_tag = @intCast(worker_id);
                initialized += 1;
                conn.sock_buf_bytes = sockBufBytes(config);
            }
            w.http1_conns = conns;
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
        const allowed = affinity.current() orelse return;
        const cpu = affinity.selectCpu(&allowed, self.worker_id, self.config.cpu_offset) orelse return;
        const target = affinity.singleCpuMask(cpu);
        if (!std.mem.eql(usize, &allowed, &target)) std.os.linux.sched_setaffinity(0, &target) catch {
            swallowed.note(.sched_setaffinity);
            return;
        };
        self.pinned_cpu = cpu;
    }

    pub fn run(
        self: *Worker,
        stop: *std.atomic.Value(bool),
        measurement_active: *std.atomic.Value(bool),
        measurement_start_ns: *std.atomic.Value(u64),
        measurement_end_ns: *std.atomic.Value(u64),
    ) void {
        self.bindCpuCore();

        var h3_deadline: ?u64 = null;
        var h3_retry_pending = false;
        if (self.http3_conns) |conns| {
            for (conns) |*conn| {
                if (stop.load(.acquire)) return;
                conn.startConnect(self.epoll_fd, &self.metrics) catch {
                    self.metrics.recordConnectErrorAt(time.nanoTimestamp());
                };
                noteExpiry(&h3_deadline, conn.getExpiry());
            }
        } else if (self.http2_conns) |conns| {
            for (conns) |*conn| {
                if (stop.load(.acquire)) return;
                conn.startConnect(self.epoll_fd, &self.metrics) catch {
                    self.metrics.recordConnectErrorAt(time.nanoTimestamp());
                };
            }
        } else if (self.http1_conns) |conns| {
            for (conns) |*conn| {
                if (stop.load(.acquire)) return;
                conn.startConnect(self.epoll_fd, &self.metrics) catch {
                    self.metrics.recordConnectErrorAt(time.nanoTimestamp());
                };
            }
        }

        var events: [256]c.epoll_event = undefined;
        var idle_streak: u32 = 0;
        var cpu_reading: ?CpuReading = null;
        var prev_loop_ns = time.nanoTimestamp();

        while (!stop.load(.acquire)) {
            if (measurement_active.load(.acquire)) {
                const cutoff_ns = measurement_end_ns.load(.acquire);
                if (!self.metrics.measurement_active) {
                    self.metrics.beginMeasurement(measurement_start_ns.load(.acquire), cutoff_ns);
                    cpu_reading = .{ .wall_ns = time.nanoTimestamp(), .cpu_ns = time.threadCpuNs() };
                } else {
                    self.metrics.measurement_end_ns = cutoff_ns;
                }
            } else {
                self.metrics.measurement_active = false;
            }
            const loop_now = time.nanoTimestamp();
            if (prev_loop_ns != 0 and loop_now > prev_loop_ns) {
                const gap_ns = loop_now - prev_loop_ns;
                if (gap_ns > 500 * std.time.ns_per_ms) {
                    std.log.warn("WORKER_GAP|worker={d}|ts_ns={d}|gap_ms={d}|rate_limited={}|awaiting={d}|idle_streak={d}", .{
                        @as(u32, @intCast(self.worker_id)),
                        loop_now,
                        gap_ns / std.time.ns_per_ms,
                        self.metrics.rate_limit_per_worker > 0,
                        self.metrics.awaiting_rate_count,
                        idle_streak,
                    });
                }
            }
            prev_loop_ns = loop_now;
            const is_draining = self.metrics.measurement_active and self.metrics.measurement_end_ns != 0 and loop_now >= self.metrics.measurement_end_ns;
            if (is_draining) {
                self.captureCutoff(&cpu_reading, loop_now);
                const drain_deadline = self.metrics.measurement_end_ns +| @min(self.timeout_ns, 5_000_000_000);
                if (loop_now >= drain_deadline or self.measuredInflight() == 0) break;
            }
            const rate_limited = self.metrics.rate_limit_per_worker > 0;
            const any_awaiting = self.metrics.awaiting_rate_count > 0;
            const timeout: c_int = blk: {
                if (is_draining and self.measuredInflight() > 0) break :blk 1;
                if (rate_limited and any_awaiting) {
                    if (self.http3_conns == null or h3_retry_pending) break :blk 1;
                    break :blk ratePollTimeout(loop_now, self.metrics.nextRateTokenNs(loop_now), h3_deadline, self.metrics.measurement_end_ns);
                }
                if (h3_deadline) |deadline| {
                    const until_ms = (deadline -| loop_now) / std.time.ns_per_ms;
                    break :blk @intCast(std.math.clamp(until_ms, 1, 100));
                }
                if (idle_streak > 5) break :blk 50;
                break :blk 10;
            };

            const n = c.epoll_wait(self.epoll_fd, &events, events.len, timeout);
            if (self.metrics.measurement_active) {
                self.metrics.measurement_end_ns = measurement_end_ns.load(.acquire);
                if (cpu_reading != null) {
                    const now = time.nanoTimestamp();
                    if (self.metrics.measurement_end_ns != 0 and now >= self.metrics.measurement_end_ns) {
                        self.captureCutoff(&cpu_reading, now);
                    }
                }
            }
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

            // 限速挂起连接需要 Worker 自驱动（ET epoll 不会重复投递），且必须在处理
            // 本轮 epoll 事件之前先分配令牌：否则持续有响应的连接会在 handleEvent
            // 内立即抢走令牌，其他等待令牌的连接仍会被饿死，最终超过服务端
            // keepalive idle timeout 后被关闭。
            if (rate_limited and self.metrics.awaiting_rate_count > 0 and self.http3_conns == null) {
                self.metrics.refillRateTokensAt(time.nanoTimestamp());
                if (shouldTickAwaiting(n, true, self.metrics.awaiting_rate_count, self.metrics.rate_tokens)) {
                    self.tickAwaitingConns();
                }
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

            // ET 模式下合并令牌重试、补流和发送，记录推进后的最近定时器。
            if (self.http3_conns) |conns| {
                const now_h3 = time.nanoTimestamp();
                const in_window = self.metrics.isMeasurementOpenAt(now_h3);
                const allow_new_streams = self.metrics.measurement_end_ns == 0 or now_h3 < self.metrics.measurement_end_ns;
                if (rate_limited and allow_new_streams) {
                    self.metrics.refillRateTokensAt(now_h3);
                }
                var driven: u64 = 0;
                var productive: u64 = 0;
                h3_deadline = null;
                h3_retry_pending = false;
                for (conns) |*conn| {
                    const sent_before = self.metrics.generator.h3_udp_datagrams_sent;
                    var drive = conn.state == .handshaking;
                    if (conn.state == .active) {
                        const may_open = allow_new_streams and (!conn.awaiting_rate or self.metrics.rate_tokens >= 1.0);
                        const needs_fill = conn.needsFill() and (may_open or !conn.control_streams_opened or conn.hasIncompleteRequests());
                        if (needs_fill) conn.fillStreams(&self.metrics);
                        drive = needs_fill or conn.pending_count > 0 or (is_draining and conn.active_stream_count > 0);
                    }
                    // driveSend 自身会检查到期；这里只为那些
                    // 其他情况下无工作的连接读取一次，发送后再读一次。
                    var expiry = if (drive) null else conn.getExpiry();
                    if (conn.state == .active and !drive) {
                        if (expiry) |at| drive = at <= now_h3;
                    }
                    if (drive) {
                        conn.driveSend(self.epoll_fd, &self.metrics) catch {
                            swallowed.note(.worker_drive);
                        };
                        expiry = conn.getExpiry();
                        if (in_window) {
                            driven += 1;
                            productive += @intFromBool(self.metrics.generator.h3_udp_datagrams_sent != sent_before);
                        }
                    }
                    h3_retry_pending = h3_retry_pending or conn.pending_count != 0 or conn.hasIncompleteRequests();
                    noteExpiry(&h3_deadline, expiry);
                }
                if (in_window) {
                    self.metrics.generator.h3_connections_scanned += conns.len;
                    self.metrics.generator.h3_connections_driven += driven;
                    self.metrics.generator.h3_scan_productive += productive;
                    self.metrics.generator.h3_scan_no_udp += driven - productive;
                }
            }

            // 周期性维护（~10Hz）：连接超时检测 + 退避到期重连
            const now = time.nanoTimestamp();
            if (now - self.last_scan_ns >= 100_000_000) {
                self.last_scan_ns = now;
                h3_deadline = self.maintainConns(now);
            }
            self.publishProgressThrottled(now);
        }
        if (measurement_active.load(.acquire) and !self.metrics.measurement_active) self.metrics.beginMeasurement(
            measurement_start_ns.load(.acquire),
            measurement_end_ns.load(.acquire),
        );
        if (self.metrics.measurement_active) {
            const now = time.nanoTimestamp();
            if (cpu_reading) |reading| reading.finish(&self.metrics.generator, now, self.worker_id);
            self.metrics.generator.h3_at_stop = self.sampleH3Pending(now);
        }
        self.abortMeasuredRequestsAtStop();
        self.publishProgress();
        // 收尾必须补发一次快照，否则监控循环最后一次差值会漏掉尾段请求
        self.publishSnapshot(0);
    }

    fn captureCutoff(self: *Worker, cpu_reading: *?CpuReading, now: u64) void {
        const reading = cpu_reading.* orelse return;
        reading.finish(&self.metrics.generator, now, self.worker_id);
        cpu_reading.* = null;
        self.metrics.generator.h3_at_cutoff = self.sampleH3Pending(now);
    }

    fn sampleH3Pending(self: *const Worker, now: u64) metrics.H3Pending {
        const conns = self.http3_conns orelse return .{};
        var result = metrics.H3Pending{ .sampled_workers = 1 };
        for (conns) |*conn| {
            result.udp_pending_packets += conn.pending_count;
            for (conn.stream_slots) |*slot| {
                if (!slot.active) continue;
                if (slot.measured) {
                    if (slot.recv_offset == 0) {
                        result.awaiting_response += 1;
                    } else {
                        result.response_started += 1;
                    }
                } else if (!slot.first_packet_sent and slot.start_ns >= self.metrics.measurement_start_ns and slot.start_ns < self.metrics.measurement_end_ns) {
                    result.first_packet_unsent += 1;
                } else {
                    continue;
                }
                result.oldest_request_age_ns = @max(result.oldest_request_age_ns, now -| slot.start_ns);
            }
        }
        return result;
    }

    fn publishProgress(self: *Worker) void {
        self.progress_completed.store(self.metrics.requests_completed, .release);
        self.progress_errors.store(self.metrics.totalErrors(), .release);
        self.progress_bytes.store(self.metrics.bytes_received, .release);
        if (self.snapshot != null) {
            self.progress_success.store(self.metrics.status_2xx, .release);
            self.progress_non_2xx.store(self.metrics.requests_completed -| self.metrics.status_2xx, .release);
            self.progress_failed.store(self.metrics.requests_failed, .release);
        }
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
        if (self.http2_conns) |conns| {
            tickAwaitingConnections(conns, self.epoll_fd, &self.metrics, &self.awaiting_cursor);
        } else if (self.http1_conns) |conns| {
            tickAwaitingConnections(conns, self.epoll_fd, &self.metrics, &self.awaiting_cursor);
        }
    }

    fn maintainConns(self: *Worker, now: u64) ?u64 {
        var nearest: ?u64 = null;
        if (self.http3_conns) |conns| {
            for (conns) |*conn| {
                conn.maintain(self.epoll_fd, &self.metrics, now, self.timeout_ns);
                noteExpiry(&nearest, conn.getExpiry());
            }
        } else if (self.http2_conns) |conns| {
            for (conns) |*conn| conn.maintain(self.epoll_fd, &self.metrics, now, self.timeout_ns);
        } else if (self.http1_conns) |conns| {
            for (conns) |*conn| conn.maintain(self.epoll_fd, &self.metrics, now, self.timeout_ns);
        }
        return nearest;
    }
};

test "worker: unexpected epoll exit is reported as a measured generator error" {
    var w = Worker{
        .worker_id = 0,
        .epoll_fd = -1,
        .config = .{},
        .allocator = std.testing.allocator,
    };
    var stop = std.atomic.Value(bool).init(false);
    var measurement_active = std.atomic.Value(bool).init(true);
    var start_ns = std.atomic.Value(u64).init(1);
    var end_ns = std.atomic.Value(u64).init(0);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &w, &stop, &measurement_active, &start_ns, &end_ns });
    thread.join();
    try std.testing.expectEqual(@as(u64, 1), w.metrics.errors_read_write);
}

test "worker: awaiting-rate connections are ticked even when epoll has events" {
    try std.testing.expect(!shouldTickAwaiting(1, true, 0, 10.0));
    try std.testing.expect(shouldTickAwaiting(0, true, 1, 0.0));
    try std.testing.expect(shouldTickAwaiting(1, true, 1, 1.0));
    try std.testing.expect(!shouldTickAwaiting(1, true, 1, 0.99));
    try std.testing.expect(!shouldTickAwaiting(1, false, 1, 10.0));
}

test "worker: awaiting-rate tick rotates connections to avoid high-index starvation" {
    const FakeConn = struct {
        awaiting_rate: bool = true,
        fn tick(self: *@This(), epoll_fd: c_int, m: *metrics.WorkerMetrics) void {
            _ = epoll_fd;
            if (m.rate_tokens >= 1.0) {
                m.rate_tokens -= 1.0;
                self.awaiting_rate = false;
            }
        }
    };
    var conns = [_]FakeConn{ .{}, .{}, .{}, .{} };
    var m = metrics.WorkerMetrics{ .rate_limit_per_worker = 1.0, .rate_tokens = 1.0 };
    var cursor: usize = 0;
    for (0..conns.len) |expected| {
        m.rate_tokens = 1.0;
        tickAwaitingConnections(conns[0..], -1, &m, &cursor);
        for (conns, 0..) |conn, idx| {
            try std.testing.expectEqual(idx > expected, conn.awaiting_rate);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), cursor);
}

test "worker: rate wait is bounded by QUIC expiry and the measurement cutoff" {
    const ms = std.time.ns_per_ms;
    try std.testing.expectEqual(@as(c_int, 3), ratePollTimeout(ms, 3 * ms + 1, null, 0));
    try std.testing.expectEqual(@as(c_int, 2), ratePollTimeout(ms, 8 * ms, 3 * ms, 0));
    try std.testing.expectEqual(@as(c_int, 1), ratePollTimeout(ms, 8 * ms, 3 * ms, 2 * ms));
    try std.testing.expectEqual(@as(c_int, 1), ratePollTimeout(3 * ms, 8 * ms, 2 * ms, 0));
    try std.testing.expectEqual(@as(c_int, 100), ratePollTimeout(ms, 1000 * ms, null, 0));
}

test "worker: H3 cutoff separates unsubmitted and measured streams from warmup" {
    const allocator = std.testing.allocator;
    const w = try Worker.init(allocator, 0, 1, .{
        .proto = .h3,
        .target_ip = "127.0.0.1",
        .url = try cli.ParsedUrl.parse("https://127.0.0.1/"),
        .streams = 4,
    });
    defer w.deinit();
    const conn = &w.http3_conns.?[0];
    conn.stream_slots[0].active = true;
    conn.stream_slots[0].start_ns = 10;
    conn.stream_slots[1].active = true;
    conn.stream_slots[1].start_ns = 20;
    conn.stream_slots[1].first_packet_sent = true;
    conn.stream_slots[1].measured = true;
    conn.stream_slots[2].active = true;
    conn.stream_slots[2].start_ns = 30;
    conn.stream_slots[2].first_packet_sent = true;
    conn.stream_slots[2].measured = true;
    conn.stream_slots[2].recv_offset = 100;
    conn.stream_slots[3].active = true;
    conn.stream_slots[3].start_ns = 5;
    conn.stream_slots[3].first_packet_sent = true;

    w.metrics.beginMeasurement(10, 100);
    const pending = w.sampleH3Pending(105);
    try std.testing.expectEqual(@as(u64, 1), pending.sampled_workers);
    try std.testing.expectEqual(@as(u64, 1), pending.first_packet_unsent);
    try std.testing.expectEqual(@as(u64, 1), pending.awaiting_response);
    try std.testing.expectEqual(@as(u64, 1), pending.response_started);
    try std.testing.expectEqual(@as(u64, 95), pending.oldest_request_age_ns);
}

fn testWorkerInitialization(allocator: std.mem.Allocator, proto: cli.Protocol) !void {
    const w = try Worker.init(allocator, 0, 2, .{
        .proto = proto,
        .target_ip = "127.0.0.1", // allow-hardcoded: 单元测试本地回环地址
        .url = try cli.ParsedUrl.parse("https://127.0.0.1/"),
    });
    w.deinit();
}

test "worker: partial initialization releases connections and epoll" {
    const initial_fd = c.epoll_create1(0);
    try std.testing.expect(initial_fd >= 0);
    _ = c.close(initial_fd);

    for ([_]cli.Protocol{ .h1, .h2, .h3 }) |proto| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, testWorkerInitialization, .{proto});
    }

    const next_fd = c.epoll_create1(0);
    try std.testing.expect(next_fd >= 0);
    defer _ = c.close(next_fd);
    try std.testing.expectEqual(initial_fd, next_fd);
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
