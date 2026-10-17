const std = @import("std");
pub const metrics = @import("../stats/metrics.zig");
pub const cli = @import("../cli.zig");
pub const http1 = @import("http1.zig");
pub const http2 = @import("http2.zig");
pub const http3 = @import("http3.zig");

pub const c = http1.c;

pub const Worker = struct {
    worker_id: usize,
    epoll_fd: c_int,
    config: cli.Config,
    metrics: metrics.WorkerMetrics = .{},
    http1_conns: ?[]http1.Http1Conn = null,
    http2_conns: ?[]http2.Http2Conn = null,
    http3_conns: ?[]http3.Http3Conn = null,
    ssl_ctx: ?*c.SSL_CTX = null,
    allocator: std.mem.Allocator,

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

        // 如果是 TLS 连接 (HTTP/1 或 HTTP/2)，初始化 OpenSSL CTX
        if (config.url.is_tls and config.proto != .h3) {
            const method = c.TLS_client_method();
            const ctx = c.SSL_CTX_new(method);
            if (ctx == null) return error.SslCtxInitFailed;
            c.SSL_CTX_set_verify(ctx, c.SSL_VERIFY_NONE, null);
            _ = c.SSL_CTX_set_min_proto_version(ctx, c.TLS1_3_VERSION);
            w.ssl_ctx = ctx;
        }

        if (config.proto == .h3) {
            w.http3_conns = try allocator.alloc(http3.Http3Conn, conns_for_this_worker);
            for (0..conns_for_this_worker) |i| {
                w.http3_conns.?[i] = try http3.Http3Conn.init(
                    allocator,
                    i,
                    config.url.host,
                    config.url.port,
                    config.bind_ip,
                    config.url.path,
                    config.url.host,
                    config.streams,
                );
            }
        } else if (config.proto == .h2) {
            w.http2_conns = try allocator.alloc(http2.Http2Conn, conns_for_this_worker);
            for (0..conns_for_this_worker) |i| {
                w.http2_conns.?[i] = try http2.Http2Conn.init(
                    allocator,
                    i,
                    config.url.host,
                    config.url.port,
                    config.bind_ip,
                    w.ssl_ctx,
                    config.url.path,
                    config.url.host,
                    config.streams,
                );
            }
        } else {
            w.http1_conns = try allocator.alloc(http1.Http1Conn, conns_for_this_worker);
            for (0..conns_for_this_worker) |i| {
                w.http1_conns.?[i] = try http1.Http1Conn.init(
                    i,
                    config.url.host,
                    config.url.port,
                    config.bind_ip,
                    config.url.is_tls,
                    w.ssl_ctx,
                    config.url.path,
                    config.url.host,
                    config.pipeline,
                );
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
                conn.cleanup(self.epoll_fd);
                conn.deinit();
            }
            self.allocator.free(conns);
        }
        if (self.http1_conns) |conns| {
            for (conns) |*conn| {
                conn.cleanup(self.epoll_fd);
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
        const target_cpu = self.worker_id % cpu_count;

        var cpuset: std.os.linux.cpu_set_t = std.mem.zeroes(std.os.linux.cpu_set_t);
        const bits_per_word = @sizeOf(usize) * 8;
        const word_idx = (target_cpu % 1024) / bits_per_word;
        const bit_idx = (target_cpu % 1024) % bits_per_word;
        cpuset[word_idx] |= (@as(usize, 1) << @truncate(bit_idx));

        _ = std.os.linux.sched_setaffinity(0, &cpuset) catch {};
    }

    pub fn run(self: *Worker, stop: *std.atomic.Value(bool)) void {
        self.bindCpuCore();

        if (self.http3_conns) |conns| {
            for (conns) |*conn| {
                conn.startConnect(self.epoll_fd, &self.metrics) catch {
                    self.metrics.errors_connect += 1;
                };
            }
        } else if (self.http2_conns) |conns| {
            for (conns) |*conn| {
                conn.startConnect(self.epoll_fd, &self.metrics) catch {
                    self.metrics.errors_connect += 1;
                };
            }
        } else if (self.http1_conns) |conns| {
            for (conns) |*conn| {
                conn.startConnect(self.epoll_fd, &self.metrics) catch {
                    self.metrics.errors_connect += 1;
                };
            }
        }

        var events: [256]c.epoll_event = undefined;

        while (!stop.load(.acquire)) {
            const n = c.epoll_wait(self.epoll_fd, &events, events.len, 10);
            if (n < 0) {
                const err = std.c._errno().*;
                if (err == c.EINTR) continue;
                break;
            }

            for (0..@intCast(n)) |i| {
                const ev = events[i];
                const conn_id = ev.data.u64;
                if (self.http3_conns) |conns| {
                    if (conn_id < conns.len) {
                        conns[conn_id].handleEvent(self.epoll_fd, ev.events, &self.metrics) catch {
                            self.metrics.errors_read_write += 1;
                        };
                    }
                } else if (self.http2_conns) |conns| {
                    if (conn_id < conns.len) {
                        conns[conn_id].handleEvent(self.epoll_fd, ev.events, &self.metrics) catch {
                            self.metrics.errors_read_write += 1;
                        };
                    }
                } else if (self.http1_conns) |conns| {
                    if (conn_id < conns.len) {
                        conns[conn_id].handleEvent(self.epoll_fd, ev.events, &self.metrics) catch {
                            self.metrics.errors_read_write += 1;
                        };
                    }
                }
            }
        }
    }
};
