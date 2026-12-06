//! Distributed task parameter snapshot and serialization for both SSH argv and Agent JSON RPC.
const std = @import("std");
const cli = @import("../cli.zig");
const remote_exec = @import("remote_exec.zig");

const Argv = remote_exec.Argv;
const renderCommand = remote_exec.renderCommand;
pub const appendNum = remote_exec.appendNum;

/// Node-level timeout grace period (seconds) on top of test duration + warmup.
pub const NODE_TIMEOUT_GRACE_S: f64 = 60.0;

/// Single source of truth for distributed task parameters across SSH argv and Agent JSON.
pub const RemoteParams = struct {
    url: []const u8,
    conns: usize,
    threads: usize,
    streams: usize,
    duration_s: f64,
    warmup_s: f64,
    warmup_explicit: bool,
    timeout_s: f64,
    proto: []const u8,
    bind_ip: []const u8,
    method: []const u8,
    headers: []const []const u8,
    data: ?[]const u8,
    pipeline: usize,
    rate: u32,
    cpu_offset: usize,
    payload_size: usize,
    tolerate_errors: bool,
    show_latency: bool,
    verify_tls: bool,
    ca_file: ?[]const u8,
    allow_mldsa: bool,
    crl_file: ?[]const u8,
    tcp_fast_open: bool,
    start_at_ns: u64,
    sock_buf_kb: u32,
    prefer_ipv6: bool,
    dns_resolver: cli.DnsResolver,
    seed: u64,

    pub fn from(cfg: cli.Config, bind_ip: []const u8, conns: usize, threads: usize, start_at_ns: u64) RemoteParams {
        return .{
            .url = cfg.raw_url,
            .conns = conns,
            .threads = threads,
            .streams = cfg.streams,
            .duration_s = cfg.duration_s,
            .warmup_s = cfg.warmup_s,
            .warmup_explicit = cfg.warmup_explicit,
            .timeout_s = cfg.timeout_s,
            .proto = @tagName(cfg.proto),
            .bind_ip = bind_ip,
            .method = cfg.method,
            .headers = cfg.headers,
            .data = cfg.data,
            .pipeline = cfg.pipeline,
            .rate = cfg.rate_limit,
            .cpu_offset = cfg.cpu_offset,
            .payload_size = cfg.payload_size,
            .tolerate_errors = cfg.tolerate_errors,
            .show_latency = cfg.show_latency,
            .verify_tls = cfg.verify_tls,
            .ca_file = cfg.ca_file,
            .allow_mldsa = cfg.allow_mldsa,
            .crl_file = cfg.crl_file,
            .tcp_fast_open = cfg.tcp_fast_open,
            .start_at_ns = start_at_ns,
            .sock_buf_kb = cfg.sock_buf_kb,
            .prefer_ipv6 = cfg.prefer_ipv6,
            .dns_resolver = cfg.dns_resolver,
            .seed = cfg.seed,
        };
    }
};

pub fn appendJsonString(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try buf.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => {
                if (ch < 0x20) {
                    try appendNum(buf, allocator, "\\u{x:0>4}", .{ch});
                } else {
                    try buf.append(allocator, ch);
                }
            },
        }
    }
    try buf.append(allocator, '"');
}

pub fn appendJsonArg(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, first: *bool, s: []const u8) !void {
    if (!first.*) try buf.append(allocator, ',');
    first.* = false;
    try appendJsonString(buf, allocator, s);
}

fn appendOptionalRemoteArgs(p: RemoteParams, sink: anytype) !void {
    if (p.warmup_explicit or p.warmup_s > 0.0) {
        try sink.add("--warmup");
        try sink.addFmt("{d:.3}s", .{p.warmup_s});
    }
    if (p.timeout_s != 10.0) {
        try sink.add("--timeout");
        try sink.addFmt("{d:.3}s", .{p.timeout_s});
    }
    if (p.method.len > 0) {
        try sink.add("--method");
        try sink.add(p.method);
    }
    for (p.headers) |h| {
        try sink.add("--header");
        try sink.add(h);
    }
    if (p.data) |d| {
        try sink.add("--data");
        try sink.add(d);
    }
    if (p.pipeline > 1) {
        try sink.add("--pipeline");
        try sink.addFmt("{d}", .{p.pipeline});
    }
    if (p.rate > 0) {
        try sink.add("--rate");
        try sink.addFmt("{d}", .{p.rate});
    }
    if (p.cpu_offset > 0) {
        try sink.add("--cpu-offset");
        try sink.addFmt("{d}", .{p.cpu_offset});
    }
    if (p.payload_size > 0) {
        try sink.add("--payload-size");
        try sink.addFmt("{d}", .{p.payload_size});
    }
    if (p.tolerate_errors) try sink.add("--tolerate-errors");
    if (p.show_latency) try sink.add("--latency");
    if (p.verify_tls) try sink.add("--verify-tls");
    if (p.ca_file) |path| {
        try sink.add("--ca-file");
        try sink.add(path);
    }
    if (p.allow_mldsa) try sink.add("--allow-mldsa");
    if (p.crl_file) |path| {
        try sink.add("--crl-file");
        try sink.add(path);
    }
    if (p.tcp_fast_open) try sink.add("--tcp-fast-open");
    if (p.sock_buf_kb > 0) {
        try sink.add("--sock-buf");
        try sink.addFmt("{d}", .{p.sock_buf_kb});
    }
    if (p.prefer_ipv6) try sink.add("--ipv6");
    if (p.dns_resolver == .zlstack) {
        try sink.add("--dns-resolver");
        try sink.add("zlstack");
    }
    if (p.seed > 0) {
        try sink.add("--seed");
        try sink.addFmt("{d}", .{p.seed});
    }
}

const JsonArgSink = struct {
    buf: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    first: *bool,
    tmp: [64]u8 = undefined,

    fn add(self: *JsonArgSink, arg: []const u8) !void {
        try appendJsonArg(self.buf, self.allocator, self.first, arg);
    }

    fn addFmt(self: *JsonArgSink, comptime fmt: []const u8, args: anytype) !void {
        const s = try std.fmt.bufPrint(&self.tmp, fmt, args);
        try appendJsonArg(self.buf, self.allocator, self.first, s);
    }
};

pub fn buildRemoteCommand(allocator: std.mem.Allocator, p: RemoteParams, remote_bin: []const u8) ![]u8 {
    return buildRemoteCommandObserved(allocator, p, remote_bin, false);
}

pub fn buildRemoteCommandObserved(allocator: std.mem.Allocator, p: RemoteParams, remote_bin: []const u8, live: bool) ![]u8 {
    var argv = Argv.init(allocator);
    defer argv.deinit();

    try argv.add("-c");
    try argv.addFmt("{d}", .{p.conns});
    try argv.add("-t");
    try argv.addFmt("{d}", .{p.threads});
    try argv.add("-s");
    try argv.addFmt("{d}", .{p.streams});
    try argv.add("-d");
    try argv.addFmt("{d:.3}s", .{p.duration_s});
    try argv.add("-p");
    try argv.add(p.proto);
    try argv.add("-b");
    try argv.add(p.bind_ip);
    try appendOptionalRemoteArgs(p, &argv);
    if (p.start_at_ns > 0) {
        try argv.add("--start-at-ns");
        try argv.addFmt("{d}", .{p.start_at_ns});
    }
    if (live) try argv.add("--live-stderr");
    try argv.add("--json");
    try argv.add(p.url);

    const hard_timeout_s: u64 = @intFromFloat(@ceil(p.duration_s + p.warmup_s + NODE_TIMEOUT_GRACE_S + 5.0));
    return renderCommand(allocator, .{
        .timeout_s = hard_timeout_s,
        .remote_bin = remote_bin,
        .subcmd = "run",
    }, &argv);
}

pub fn buildAgentBody(allocator: std.mem.Allocator, p: RemoteParams) ![]u8 {
    return buildAgentBodyObserved(allocator, p, false);
}

pub fn buildAgentBodyObserved(allocator: std.mem.Allocator, p: RemoteParams, live: bool) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);

    try buf.appendSlice(allocator, "{\"target_url\":");
    try appendJsonString(&buf, allocator, p.url);
    try appendNum(&buf, allocator, ",\"concurrency\":{d},\"threads\":{d},\"streams\":{d},\"duration_s\":{d:.3},\"proto\":", .{
        p.conns, p.threads, p.streams, p.duration_s,
    });
    try appendJsonString(&buf, allocator, p.proto);
    if (p.start_at_ns > 0) try appendNum(&buf, allocator, ",\"t0_ns\":{d}", .{p.start_at_ns});

    if (live) try buf.appendSlice(allocator, ",\"live_samples\":true");
    try buf.appendSlice(allocator, ",\"extra_args\":[");
    var first = true;
    var sink = JsonArgSink{ .buf = &buf, .allocator = allocator, .first = &first };
    if (p.bind_ip.len > 0) {
        try sink.add("--bind");
        try sink.add(p.bind_ip);
    }
    try appendOptionalRemoteArgs(p, &sink);
    try buf.appendSlice(allocator, "]}");
    return buf.toOwnedSlice(allocator);
}
