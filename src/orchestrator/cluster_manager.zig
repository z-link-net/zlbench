//! Agent 集群节点管理与健康/指标汇总。
const std = @import("std");
const time = @import("../stats/time.zig");

pub const AgentNode = struct {
    host: []const u8,
    port: u16 = 9091,
    healthy: bool = false,
    qps: f64 = 0.0,
    p99_ms: f64 = 0.0,
    errors: u64 = 0,
};

pub const AgentClusterManager = struct {
    allocator: std.mem.Allocator,
    nodes: std.ArrayListUnmanaged(AgentNode),

    pub fn init(allocator: std.mem.Allocator) AgentClusterManager {
        return .{
            .allocator = allocator,
            .nodes = .empty,
        };
    }

    pub fn deinit(self: *AgentClusterManager) void {
        self.nodes.deinit(self.allocator);
    }

    pub fn addNode(self: *AgentClusterManager, host: []const u8, port: u16) !void {
        try self.nodes.append(self.allocator, .{
            .host = host,
            .port = port,
            .healthy = true,
        });
    }

    /// 纳秒级屏障广播：为所有 Agent 计算统一的将来发射时刻 T0
    pub fn computeT0Barrier(delay_ms: u64) u64 {
        const now = time.nanoTimestamp();
        return now + delay_ms * 1_000_000;
    }

    /// 聚合所有集群节点的性能指标
    pub fn aggregateMetrics(self: *const AgentClusterManager) struct { total_qps: f64, max_p99_ms: f64, total_errors: u64 } {
        var total_qps: f64 = 0.0;
        var max_p99: f64 = 0.0;
        var total_errors: u64 = 0;

        for (self.nodes.items) |node| {
            if (node.healthy) {
                total_qps += node.qps;
                if (node.p99_ms > max_p99) max_p99 = node.p99_ms;
                total_errors += node.errors;
            }
        }
        return .{
            .total_qps = total_qps,
            .max_p99_ms = max_p99,
            .total_errors = total_errors,
        };
    }
};

test "cluster_manager: Agent Cluster Manager node addition and metrics aggregation" {
    const allocator = std.testing.allocator;
    var mgr = AgentClusterManager.init(allocator);
    defer mgr.deinit();

    try mgr.addNode("192.168.2.31", 9091);
    try mgr.addNode("192.168.2.32", 9091);
    try mgr.addNode("192.168.2.33", 9091);

    try std.testing.expectEqual(@as(usize, 3), mgr.nodes.items.len);

    mgr.nodes.items[0].qps = 20000.0;
    mgr.nodes.items[0].p99_ms = 4.2;
    mgr.nodes.items[1].qps = 22000.0;
    mgr.nodes.items[1].p99_ms = 5.1;
    mgr.nodes.items[2].qps = 18000.0;
    mgr.nodes.items[2].p99_ms = 3.9;

    const agg = mgr.aggregateMetrics();
    try std.testing.expectEqual(@as(f64, 60000.0), agg.total_qps);
    try std.testing.expectEqual(@as(f64, 5.1), agg.max_p99_ms);

    const t0 = AgentClusterManager.computeT0Barrier(1000);
    try std.testing.expect(t0 > time.nanoTimestamp());
}
