//! P7 D7.1: 服务端 per-App/物理 owner 采样 JSON 解析（zlstack mgmt app runtime schema）。
//!
//! 当前只提供离线解析/校验原语与测试；后续由采样器从服务端 mgmt 接口读取后使用。

const std = @import("std");

pub const OwnerSample = struct {
    queue_id: u16 = 0,
    owner_id: u16 = 0,
};

pub const AppSample = struct {
    app_id: u32 = 0,
    runtime_slot: u32 = 0,
    generation: u64 = 0,
    running: bool = false,
    worker_tx_ns: u64 = 0,
    direct_tx_consumed: u64 = 0,
    direct_tx_bytes: u64 = 0,
    direct_tx_dropped: u64 = 0,
    direct_tx_retries: u64 = 0,
    direct_tx_lane_age_ns_sum: u64 = 0,
    direct_tx_lane_age_ns_max: u64 = 0,
    direct_tx_send_ns_sum: u64 = 0,
    direct_tx_send_ns_max: u64 = 0,
    direct_tx_budget_yields: u64 = 0,
    direct_tx_pending_full: u64 = 0,
    direct_tx_pending_max: u64 = 0,
    rx_buf_cache_local_hits: u64 = 0,
    rx_buf_cache_refill_starvation: u64 = 0,
    rx_buf_cache_remote_return_batches: u64 = 0,
    rx_buf_cache_remote_return_buffers: u64 = 0,
    rx_buf_cache_occupancy_max: u64 = 0,
    owners: []OwnerSample = &.{},
};

pub const Sample = struct {
    /// 服务端采样墙钟时间戳（与客户端 timeseries window_* 同一 REALTIME 时钟域，0 表示未提供）。
    sample_time_ns: u64 = 0,
    app_runtime_count: u32 = 0,
    copied_count: u32 = 0,
    truncated: bool = false,
    apps: []AppSample = &.{},

    pub fn deinit(self: *Sample, allocator: std.mem.Allocator) void {
        for (self.apps) |app| {
            if (app.owners.len > 0) allocator.free(app.owners);
        }
        if (self.apps.len > 0) allocator.free(self.apps);
        self.apps = &.{};
    }
};

fn u64Field(obj: std.json.ObjectMap, key: []const u8) u64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |i| if (i > 0) @intCast(i) else 0,
        .float => |f| if (f > 0) @intFromFloat(f) else 0,
        else => 0,
    };
}

fn u32Field(obj: std.json.ObjectMap, key: []const u8) u32 {
    return @truncate(u64Field(obj, key));
}

fn boolField(obj: std.json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return switch (v) {
        .bool => |b| b,
        else => false,
    };
}

pub fn parse(allocator: std.mem.Allocator, json_text: []const u8) !Sample {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_text, .{}) catch return error.BadJson;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |obj| obj,
        else => return error.BadSchema,
    };
    const runtimes_val = root.get("app_runtimes") orelse return error.BadSchema;
    const runtimes = switch (runtimes_val) {
        .array => |arr| arr,
        else => return error.BadSchema,
    };

    var apps = try allocator.alloc(AppSample, runtimes.items.len);
    var initialized: usize = 0;
    errdefer {
        for (apps[0..initialized]) |app| {
            if (app.owners.len > 0) allocator.free(app.owners);
        }
        allocator.free(apps);
    }
    for (runtimes.items, 0..) |item, idx| {
        const obj = switch (item) {
            .object => |o| o,
            else => return error.BadSchema,
        };
        if (obj.get("app_id") == null or obj.get("runtime_slot") == null or obj.get("generation") == null) {
            return error.BadSchema;
        }
        var app = AppSample{
            .app_id = u32Field(obj, "app_id"),
            .runtime_slot = u32Field(obj, "runtime_slot"),
            .generation = u64Field(obj, "generation"),
            .running = boolField(obj, "running"),
            .worker_tx_ns = u64Field(obj, "worker_tx_ns"),
            .direct_tx_consumed = u64Field(obj, "direct_tx_consumed"),
            .direct_tx_bytes = u64Field(obj, "direct_tx_bytes"),
            .direct_tx_dropped = u64Field(obj, "direct_tx_dropped"),
            .direct_tx_retries = u64Field(obj, "direct_tx_retries"),
            .direct_tx_lane_age_ns_sum = u64Field(obj, "direct_tx_lane_age_ns_sum"),
            .direct_tx_lane_age_ns_max = u64Field(obj, "direct_tx_lane_age_ns_max"),
            .direct_tx_send_ns_sum = u64Field(obj, "direct_tx_send_ns_sum"),
            .direct_tx_send_ns_max = u64Field(obj, "direct_tx_send_ns_max"),
            .direct_tx_budget_yields = u64Field(obj, "direct_tx_budget_yields"),
            .direct_tx_pending_full = u64Field(obj, "direct_tx_pending_full"),
            .direct_tx_pending_max = u64Field(obj, "direct_tx_pending_max"),
            .rx_buf_cache_local_hits = u64Field(obj, "rx_buf_cache_local_hits"),
            .rx_buf_cache_refill_starvation = u64Field(obj, "rx_buf_cache_refill_starvation"),
            .rx_buf_cache_remote_return_batches = u64Field(obj, "rx_buf_cache_remote_return_batches"),
            .rx_buf_cache_remote_return_buffers = u64Field(obj, "rx_buf_cache_remote_return_buffers"),
            .rx_buf_cache_occupancy_max = u64Field(obj, "rx_buf_cache_occupancy_max"),
        };
        if (obj.get("physical_owners")) |owners_val| {
            switch (owners_val) {
                .array => |arr| {
                    if (arr.items.len > 0) {
                        var owners = try allocator.alloc(OwnerSample, arr.items.len);
                        var oi: usize = 0;
                        errdefer {
                            allocator.free(owners);
                        }
                        for (arr.items) |owner_item| {
                            const o_obj = switch (owner_item) {
                                .object => |o| o,
                                else => continue,
                            };
                            owners[oi] = .{
                                .queue_id = @truncate(u64Field(o_obj, "queue_id")),
                                .owner_id = @truncate(u64Field(o_obj, "owner_id")),
                            };
                            oi += 1;
                        }
                        app.owners = owners[0..oi];
                    }
                },
                else => return error.BadSchema,
            }
        }
        apps[idx] = app;
        initialized += 1;
    }
    return .{
        .sample_time_ns = u64Field(root, "sample_time_ns"),
        .app_runtime_count = u32Field(root, "app_runtime_count"),
        .copied_count = u32Field(root, "copied_count"),
        .truncated = boolField(root, "truncated"),
        .apps = apps,
    };
}

test "server_sample: parses per-app direct/cache metrics and physical owner mapping" {
    const fixture =
        \\{"app_runtime_count":2,"copied_count":2,"truncated":false,"app_runtimes":[
        \\{"app_id":7,"runtime_slot":10,"generation":3,"running":true,"worker_tx_ns":55,"direct_tx_consumed":12,"direct_tx_bytes":4096,"direct_tx_dropped":1,"direct_tx_retries":2,"direct_tx_lane_age_ns_sum":300,"direct_tx_lane_age_ns_max":200,"direct_tx_send_ns_sum":500,"direct_tx_send_ns_max":400,"direct_tx_budget_yields":3,"direct_tx_pending_full":4,"direct_tx_pending_max":5,"rx_buf_cache_local_hits":6,"rx_buf_cache_refill_starvation":1,"rx_buf_cache_remote_return_batches":2,"rx_buf_cache_remote_return_buffers":8,"rx_buf_cache_occupancy_max":16,"physical_owners":[{"queue_id":0,"owner_id":1},{"queue_id":2,"owner_id":3}]},
        \\{"app_id":8,"runtime_slot":11,"generation":4,"running":false,"direct_tx_consumed":0}
        \\]}
    ;
    var sample = try parse(std.testing.allocator, fixture);
    defer sample.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 2), sample.app_runtime_count);
    try std.testing.expectEqual(@as(usize, 2), sample.apps.len);
    const a = sample.apps[0];
    try std.testing.expectEqual(@as(u32, 7), a.app_id);
    try std.testing.expect(a.running);
    try std.testing.expectEqual(@as(u64, 12), a.direct_tx_consumed);
    try std.testing.expectEqual(@as(u64, 4096), a.direct_tx_bytes);
    try std.testing.expectEqual(@as(u64, 4), a.direct_tx_pending_full);
    try std.testing.expectEqual(@as(u64, 16), a.rx_buf_cache_occupancy_max);
    try std.testing.expectEqual(@as(usize, 2), a.owners.len);
    try std.testing.expectEqual(@as(u16, 2), a.owners[1].queue_id);
    try std.testing.expectEqual(@as(u16, 3), a.owners[1].owner_id);
    try std.testing.expect(!sample.apps[1].running);
    try std.testing.expectEqual(@as(usize, 0), sample.apps[1].owners.len);
}

test "server_sample: rejects malformed schema fail-closed" {
    try std.testing.expectError(error.BadJson, parse(std.testing.allocator, "not-json"));
    try std.testing.expectError(error.BadSchema, parse(std.testing.allocator, "{\"app_runtimes\":{}}"));
    try std.testing.expectError(error.BadSchema, parse(std.testing.allocator, "{\"app_runtimes\":[{\"app_id\":1}]}"));
}
