//! Cluster 节点 Agent 的发现、健康探测、RPC 与远端客户端指标解析。
//!
//! 从 cluster_worker.zig 拆出（按部署/探测/结果回收职责重构）。本模块只负责
//! agent 传输与响应解析，不持有 WorkerCtx 生命周期。

const std = @import("std");
const config_mod = @import("../config/config.zig");
const Endpoint = config_mod.Endpoint;
const address = @import("../proto/address.zig");
const build_options = @import("build_options");
const http_request = @import("../proto/http_request.zig");
const metrics = @import("../stats/metrics.zig");
const cluster_types = @import("cluster_types.zig");
const NodeResult = cluster_types.NodeResult;
const remote_exec = @import("remote_exec.zig");
const execSsh = remote_exec.execSsh;
const cluster_deploy = @import("cluster_deploy.zig");
const hasAddress = cluster_deploy.hasAddress;

const agent_socket = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("netdb.h");
    @cInclude("unistd.h");
    @cInclude("errno.h");
});

pub const AgentHttpResponse = struct {
    code: u16,
    body: []const u8,
};

pub fn lookupAgent(allocator: std.mem.Allocator, host: []const u8, port: u16) !*agent_socket.addrinfo {
    const host_z = try allocator.dupeZ(u8, host);
    defer allocator.free(host_z);
    var port_buf: [16]u8 = undefined;
    const port_str = try std.fmt.bufPrintZ(&port_buf, "{d}", .{port});
    var hints = std.mem.zeroes(agent_socket.addrinfo);
    hints.ai_family = agent_socket.AF_UNSPEC;
    hints.ai_socktype = agent_socket.SOCK_STREAM;
    var addr_list: ?*agent_socket.addrinfo = null;
    if (agent_socket.getaddrinfo(host_z.ptr, port_str.ptr, &hints, &addr_list) != 0) return error.AgentLookupFailed;
    return addr_list orelse error.AgentLookupFailed;
}

pub const EndpointProbe = struct {
    reachable: bool = true,
    free_slots: ?u64 = null,
    source_present: ?bool = null,
    error_reason: ?[]const u8 = null,
};

pub fn probeEndpoint(allocator: std.mem.Allocator, cfg: *const config_mod.ClusterConfig, endpoint: Endpoint) !EndpointProbe {
    if (endpoint.local) return .{};
    if (!cfg.use_agent_mode) {
        const result = try execSsh(allocator, cfg.bind_ip, endpoint.ssh_host, "ip -o addr show", .{
            .host_key_policy = cfg.host_key_policy,
            .timeout_s = 4,
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) return error.SshProbeFailed;
        return .{ .source_present = if (endpoint.bind_ip.len > 0) hasAddress(result.stdout, endpoint.bind_ip) else null };
    }

    const addresses = try lookupAgent(allocator, endpoint.ssh_host, cfg.agent_port);
    defer agent_socket.freeaddrinfo(addresses);
    var buf: [2048]u8 = undefined;
    const reply = try sendAgentRpc(addresses, "GET /agent/v1/health HTTP/1.1\r\nHost: zlbench-agent\r\nConnection: close\r\n\r\n", &buf);
    if (reply.code != 200) return error.AgentHealthFailed;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, reply.body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.AgentHealthFailed;
    const fields = parsed.value.object;
    var result: EndpointProbe = .{};
    if (fields.get("max_tasks")) |max| {
        const busy = fields.get("busy_tasks") orelse return error.AgentHealthFailed;
        if (max != .integer or busy != .integer or max.integer < 0 or busy.integer < 0) return error.AgentHealthFailed;
        result.free_slots = @intCast(max.integer -| @min(max.integer, busy.integer));
    }
    if (endpoint.bind_ip.len > 0) {
        result.source_present = probeAgentSource(allocator, addresses, endpoint.bind_ip, &buf) catch |err| {
            result.error_reason = @errorName(err);
            return result;
        };
    }
    return result;
}

fn probeAgentSource(allocator: std.mem.Allocator, addresses: *agent_socket.addrinfo, source: []const u8, buf: []u8) !?bool {
    if (std.mem.indexOfScalar(u8, source, 0) != null or address.parseBindLiteral(source) == null) return error.InvalidSourceIp;
    const token = if (std.c.getenv("ZLBENCH_API_TOKEN")) |p| std.mem.span(p) else "";
    if (std.mem.indexOfAny(u8, token, "\r\n") != null) return error.InvalidAgentToken;
    const auth = if (token.len > 0) try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}\r\n", .{token}) else "";
    defer if (auth.len > 0) allocator.free(auth);
    const request = try std.fmt.allocPrint(allocator, "POST /agent/v1/probe/source HTTP/1.1\r\nHost: zlbench-agent\r\n{s}Content-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ auth, source.len, source });
    defer allocator.free(request);
    const reply = try sendAgentRpc(addresses, request, buf);
    if (reply.code == 404) return null;
    if (reply.code == 401) return error.AgentProbeUnauthorized;
    if (reply.code != 200) return error.AgentSourceProbeFailed;
    const parsed = try std.json.parseFromSlice(struct { source_present: bool }, allocator, reply.body, .{});
    defer parsed.deinit();
    return parsed.value.source_present;
}

pub fn sendAgentRpc(addresses: *agent_socket.addrinfo, req: []const u8, buf: []u8) !AgentHttpResponse {
    var next: ?*agent_socket.addrinfo = addresses;
    while (next) |ai| : (next = ai.ai_next) {
        const fd = agent_socket.socket(ai.ai_family, ai.ai_socktype, ai.ai_protocol);
        if (fd < 0) continue;
        defer _ = agent_socket.close(fd);
        const tv = agent_socket.struct_timeval{ .tv_sec = 2, .tv_usec = 0 };
        _ = agent_socket.setsockopt(fd, agent_socket.SOL_SOCKET, agent_socket.SO_RCVTIMEO, &tv, @sizeOf(agent_socket.struct_timeval));
        _ = agent_socket.setsockopt(fd, agent_socket.SOL_SOCKET, agent_socket.SO_SNDTIMEO, &tv, @sizeOf(agent_socket.struct_timeval));
        if (agent_socket.connect(fd, ai.ai_addr, ai.ai_addrlen) != 0) continue;

        var sent: usize = 0;
        while (sent < req.len) {
            const n = agent_socket.send(fd, req[sent..].ptr, req.len - sent, agent_socket.MSG_NOSIGNAL);
            if (n < 0 and std.c._errno().* == agent_socket.EINTR) continue;
            if (n <= 0) return error.AgentSendFailed;
            sent += @intCast(n);
        }

        const data = try http_request.readResponse(fd, buf);
        const line_end = std.mem.indexOf(u8, data, "\r\n") orelse return error.InvalidAgentHttpResponse;
        var line = std.mem.splitScalar(u8, data[0..line_end], ' ');
        const version = line.next() orelse return error.InvalidAgentHttpResponse;
        if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0"))
            return error.InvalidAgentHttpResponse;
        const code = try std.fmt.parseInt(u16, line.next() orelse return error.InvalidAgentHttpResponse, 10);
        const body_start = std.mem.indexOf(u8, data, "\r\n\r\n") orelse return error.InvalidAgentHttpResponse;
        return .{ .code = code, .body = data[body_start + 4 ..] };
    }
    return error.AgentConnectFailed;
}

pub fn agentBuildMatches(object: std.json.ObjectMap) bool {
    const sha = object.get("git_sha") orelse return false;
    return sha == .string and std.mem.eql(u8, sha.string, build_options.git_sha);
}

pub fn agentTaskId(object: std.json.ObjectMap) ?u64 {
    const id = object.get("task_id") orelse return null;
    return if (id == .integer and id.integer > 0) @intCast(id.integer) else null;
}

pub fn acceptedTaskId(allocator: std.mem.Allocator, body: []const u8) !u64 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.MissingAgentTaskId;
    return agentTaskId(parsed.value.object) orelse error.MissingAgentTaskId;
}

test "cluster: dispatch task ID must be a positive integer" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(u64, 42), try acceptedTaskId(allocator, "{\"task_id\":42}"));
    for ([_][]const u8{ "{}", "{\"task_id\":0}", "{\"task_id\":-1}", "{\"task_id\":\"42\"}" }) |body| {
        try std.testing.expectError(error.MissingAgentTaskId, acceptedTaskId(allocator, body));
    }
}

pub fn readRemoteNumber(object: std.json.ObjectMap, key: []const u8) ?f64 {
    const value = object.get(key) orelse return null;
    const number: f64 = switch (value) {
        .integer => @floatFromInt(value.integer),
        .float => value.float,
        else => return null,
    };
    return if (std.math.isFinite(number) and number >= 0) number else null;
}

/// Missing or malformed remote validity and telemetry cannot establish a valid sample.
pub fn applyRemoteClientMetrics(result: *NodeResult, root: std.json.Value) void {
    result.remote_valid = false;
    result.client_saturation = "unknown";
    if (root != .object) return;
    for ([_][]const u8{ "requests_drained_completed", "requests_drained_failed", "requests_drained_non_2xx" }) |field| {
        const value = root.object.get(field) orelse return;
        if (value != .integer or value.integer < 0) return;
    }
    const drain_duration = root.object.get("drain_duration_s") orelse return;
    if (drain_duration == .float) {
        if (!std.math.isFinite(drain_duration.float) or drain_duration.float < 0) return;
    } else if (drain_duration != .integer or drain_duration.integer < 0) return;
    var has_samples = false;
    var has_cpu = false;
    var has_saturation = false;
    if (root.object.get("client_samples")) |v| {
        if (v == .integer and v.integer > 0) {
            result.client_samples = @intCast(v.integer);
            has_samples = true;
        }
    }
    if (root.object.get("client_cpu_pct_peak")) |v| {
        if (v == .float and std.math.isFinite(v.float) and v.float >= 0) {
            result.client_cpu_pct_peak = v.float;
            has_cpu = true;
        }
        if (v == .integer and v.integer >= 0) {
            result.client_cpu_pct_peak = @floatFromInt(v.integer);
            has_cpu = true;
        }
    }
    if (root.object.get("client_saturation")) |v| {
        if (v == .string) {
            if (std.mem.eql(u8, v.string, "none")) {
                result.client_saturation = "none";
                has_saturation = true;
            } else if (std.mem.eql(u8, v.string, "critical")) {
                result.client_saturation = "critical";
                has_saturation = true;
            } else if (std.mem.eql(u8, v.string, "warning")) {
                result.client_saturation = "warning";
                has_saturation = true;
            }
        }
    }
    if (root.object.get("valid")) |v| {
        if (v == .bool) result.remote_valid = v.bool and has_samples and has_cpu and has_saturation;
    }
}

pub fn addRemoteClientMetrics(agg: *metrics.AggregatedMetrics, result: *const NodeResult) void {
    agg.client_samples +|= result.client_samples;
    agg.client_softnet_drops +|= result.client_softnet_drops orelse 0;
    agg.client_cpu_pct_peak = @max(agg.client_cpu_pct_peak, result.client_cpu_pct_peak);
    if (std.mem.eql(u8, result.client_saturation, "critical")) {
        agg.client_saturation = "critical";
    } else if (std.mem.eql(u8, result.client_saturation, "warning") and
        !std.mem.eql(u8, agg.client_saturation, "critical"))
    {
        agg.client_saturation = "warning";
    }
}

pub fn freeAddresses(addresses: *agent_socket.addrinfo) void {
    agent_socket.freeaddrinfo(addresses);
}
