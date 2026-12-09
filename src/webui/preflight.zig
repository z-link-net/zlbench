//! WebUI 运行前预检：并行探测节点可用性。
const std = @import("std");
const cluster = @import("../orchestrator/cluster.zig");
const time = @import("../stats/time.zig");
const signals = @import("../signals.zig");
const futex = @import("futex.zig");

const allocator = std.heap.page_allocator;
const worker_limit = 8;
const budget_ns = 5_000_000_000;
var active_workers: std.atomic.Value(usize) = .init(0);

pub const Item = struct {
    host: []const u8,
    bind_ip: []const u8,
    conns: usize,
    required_slots: usize,
    probe: cluster.EndpointProbe,
    state: enum { ready, unverified, failed },
    reason: ?[]const u8,
};

const Batch = struct {
    arena: std.heap.ArenaAllocator,
    cfg: cluster.config_mod.ClusterConfig,
    endpoints: []cluster.Endpoint,
    results: []?cluster.EndpointProbe,
    deadline_ns: u64,
    lock: futex.FutexMutex = .{},
    next: usize = 0,
    done: usize = 0,
    refs: std.atomic.Value(usize) = .init(1),

    fn create(cfg: *const cluster.config_mod.ClusterConfig, endpoints: []const cluster.Endpoint) !*Batch {
        const batch = try allocator.create(Batch);
        errdefer allocator.destroy(batch);
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const scratch = arena.allocator();
        const copied = try scratch.dupe(cluster.Endpoint, endpoints);
        for (copied) |*endpoint| {
            endpoint.ssh_host = try scratch.dupe(u8, endpoint.ssh_host);
            endpoint.bind_ip = try scratch.dupe(u8, endpoint.bind_ip);
        }
        const results = try scratch.alloc(?cluster.EndpointProbe, endpoints.len);
        @memset(results, null);
        const ssh_bind = if (cfg.bind_ip) |ip| try scratch.dupe(u8, ip) else null;
        const host_key_policy = try scratch.dupe(u8, cfg.host_key_policy);
        batch.* = .{
            .arena = arena,
            .cfg = .{
                .bind_ip = ssh_bind,
                .host_key_policy = host_key_policy,
                .use_agent_mode = cfg.use_agent_mode,
                .agent_port = cfg.agent_port,
            },
            .endpoints = copied,
            .results = results,
            .deadline_ns = time.nanoTimestamp() +| budget_ns,
        };
        return batch;
    }

    fn release(self: *Batch) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.arena.deinit();
            allocator.destroy(self);
        }
    }

    fn claim(self: *Batch) ?usize {
        self.lock.lock();
        defer self.lock.unlock();
        while (self.next < self.endpoints.len and self.endpoints[self.next].local) self.next += 1;
        if (self.next == self.endpoints.len or signals.requested() or time.nanoTimestamp() >= self.deadline_ns) return null;
        const index = self.next;
        self.next += 1;
        return index;
    }

    fn run(self: *Batch) void {
        defer self.release();
        defer _ = active_workers.fetchSub(1, .acq_rel);
        while (self.claim()) |index| {
            const probe = cluster.probeEndpoint(allocator, &self.cfg, self.endpoints[index]) catch |err| cluster.EndpointProbe{
                .reachable = false,
                .error_reason = @errorName(err),
            };
            self.lock.lock();
            if (time.nanoTimestamp() <= self.deadline_ns) self.results[index] = probe;
            self.done += 1;
            self.lock.unlock();
        }
    }
};

pub fn check(
    scratch: std.mem.Allocator,
    cfg: *const cluster.config_mod.ClusterConfig,
    endpoints: []const cluster.Endpoint,
    connections: usize,
) ![]Item {
    const items = try scratch.alloc(Item, endpoints.len);
    errdefer scratch.free(items);
    var remote_count: usize = 0;
    for (endpoints) |endpoint| {
        if (!endpoint.local) remote_count += 1;
    }
    const batch = if (remote_count > 0) try Batch.create(cfg, endpoints) else null;
    defer if (batch) |b| b.release();

    var started: usize = 0;
    if (batch) |b| {
        for (0..@min(worker_limit, remote_count)) |_| {
            if (active_workers.fetchAdd(1, .acq_rel) >= worker_limit) {
                _ = active_workers.fetchSub(1, .acq_rel);
                break;
            }
            _ = b.refs.fetchAdd(1, .monotonic);
            const thread = std.Thread.spawn(.{}, Batch.run, .{b}) catch {
                _ = active_workers.fetchSub(1, .acq_rel);
                b.release();
                break;
            };
            thread.detach();
            started += 1;
        }
        if (started > 0) {
            while (!signals.requested()) {
                b.lock.lock();
                const done = b.done == remote_count;
                b.lock.unlock();
                const now = time.nanoTimestamp();
                if (done or now >= b.deadline_ns) break;
                time.sleepNs(@min(5_000_000, b.deadline_ns - now));
            }
        }
    }

    if (batch) |b| b.lock.lock();
    defer if (batch) |b| b.lock.unlock();
    for (endpoints, 0..) |endpoint, i| {
        var required_slots: usize = 0;
        if (cfg.use_agent_mode and !endpoint.local) {
            for (endpoints) |other| {
                if (!other.local and std.mem.eql(u8, endpoint.ssh_host, other.ssh_host)) required_slots += 1;
            }
        }
        const probe: cluster.EndpointProbe = if (endpoint.local) .{} else batch.?.results[i] orelse .{
            .reachable = false,
            .error_reason = if (started == 0) "PreflightWorkersUnavailable" else "PreflightTimeout",
        };
        const reason: ?[]const u8 = if (probe.error_reason) |err|
            err
        else if (!probe.reachable)
            "EndpointUnreachable"
        else if (probe.source_present == false)
            "SourceIpUnavailable"
        else if (probe.free_slots) |slots|
            if (slots < required_slots) "InsufficientAgentSlots" else null
        else
            null;
        items[i] = .{
            .host = endpoint.ssh_host,
            .bind_ip = if (endpoint.local) "" else endpoint.bind_ip,
            .conns = connections / endpoints.len + @as(usize, @intFromBool(i < connections % endpoints.len)),
            .required_slots = required_slots,
            .probe = probe,
            .state = if (reason != null) .failed else if (!endpoint.local and
                ((cfg.use_agent_mode and probe.free_slots == null) or (endpoint.bind_ip.len > 0 and probe.source_present == null)))
                .unverified
            else
                .ready,
            .reason = reason,
        };
    }
    return items;
}
