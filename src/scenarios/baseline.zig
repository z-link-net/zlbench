const std = @import("std");
pub const config_mod = @import("../config/config.zig");
pub const ZlbenchConfig = config_mod.ZlbenchConfig;

pub fn runBaseline(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, args: []const []const u8) !void {
    if (args.len < 1) {
        std.debug.print("Usage: zlbench baseline <check|capture> [options]\n", .{});
        std.debug.print("Commands:\n", .{});
        std.debug.print("  check <result.json> [--baseline <file>]   Verify result against baseline SLA\n", .{});
        std.debug.print("  capture <result.json> [-o <file>]         Capture test result as new baseline\n", .{});
        std.process.exit(1);
    }

    const subaction = args[0];
    if (std.mem.eql(u8, subaction, "check")) {
        try checkBaseline(allocator, zl_cfg, args[1..]);
    } else if (std.mem.eql(u8, subaction, "capture")) {
        try captureBaseline(allocator, args[1..]);
    } else {
        std.debug.print("Error: unknown baseline action '{s}'. Expected 'check' or 'capture'.\n", .{subaction});
        std.process.exit(1);
    }
}

fn checkBaseline(allocator: std.mem.Allocator, zl_cfg: ZlbenchConfig, args: []const []const u8) !void {
    if (args.len < 1) {
        std.debug.print("Error: 'baseline check' requires a result JSON file path.\n", .{});
        std.debug.print("Usage: zlbench baseline check <result.json> [--baseline <baseline.json>]\n", .{});
        std.process.exit(1);
    }

    const result_path = args[0];
    var baseline_path = zl_cfg.baseline.file;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--baseline") or std.mem.eql(u8, args[i], "-b")) {
            i += 1;
            if (i < args.len) baseline_path = args[i];
        }
    }

    // 读取测试结果文件
    const io = std.Io.Threaded.global_single_threaded.io();
    const result_text = std.Io.Dir.cwd().readFileAlloc(io, result_path, allocator, .limited(10 * 1024 * 1024)) catch |err| {
        std.debug.print("Error: cannot read result file '{s}': {}\n", .{ result_path, err });
        std.process.exit(1);
    };
    defer allocator.free(result_text);

    // 读取基线文件
    const base_text = std.Io.Dir.cwd().readFileAlloc(io, baseline_path, allocator, .limited(10 * 1024 * 1024)) catch |err| {
        std.debug.print("Error: cannot read baseline file '{s}': {}\n", .{ baseline_path, err });
        std.process.exit(1);
    };
    defer allocator.free(base_text);

    // 解析 JSON
    var parsed_res = try std.json.parseFromSlice(std.json.Value, allocator, result_text, .{});
    defer parsed_res.deinit();

    var parsed_base = try std.json.parseFromSlice(std.json.Value, allocator, base_text, .{});
    defer parsed_base.deinit();

    const cur_root = parsed_res.value;
    const base_root = parsed_base.value;

    var cur_qps: f64 = 0.0;
    var cur_p99: f64 = 0.0;
    var cur_err_rate: f64 = 0.0;

    // 提取当前测试核心指标
    if (cur_root.object.get("qps")) |q| {
        cur_qps = switch (q) {
            .float => |f| f,
            .integer => |int| @as(f64, @floatFromInt(int)),
            else => 0.0,
        };
    }
    if (cur_root.object.get("latency_ms")) |lat| {
        if (lat.object.get("p99")) |p| {
            cur_p99 = switch (p) {
                .float => |f| f,
                .integer => |int| @as(f64, @floatFromInt(int)),
                else => 0.0,
            };
        }
    }
    if (cur_root.object.get("requests_failed")) |failed| {
        const f_cnt: f64 = switch (failed) {
            .integer => |int| @as(f64, @floatFromInt(int)),
            else => 0.0,
        };
        var total_reqs: f64 = 0.0;
        if (cur_root.object.get("requests_completed")) |comp| {
            total_reqs = f_cnt + switch (comp) {
                .integer => |int| @as(f64, @floatFromInt(int)),
                else => 0.0,
            };
        }
        if (total_reqs > 0) cur_err_rate = (f_cnt * 100.0) / total_reqs;
    }

    // 提取基线指标（优先从 levels 获取匹配的档位或最高档位）
    var base_qps: f64 = 0.0;
    var base_p99: f64 = 0.0;

    var qps_threshold_pct = zl_cfg.baseline.qps_regression_pct;
    var p99_threshold_pct = zl_cfg.baseline.p99_regression_pct;
    var max_err_rate = zl_cfg.baseline.max_error_rate_pct;

    if (base_root.object.get("thresholds")) |th| {
        if (th.object.get("qps_regression_pct")) |v| {
            if (v == .float) qps_threshold_pct = v.float;
            if (v == .integer) qps_threshold_pct = @as(f64, @floatFromInt(v.integer));
        }
        if (th.object.get("p99_regression_pct")) |v| {
            if (v == .float) p99_threshold_pct = v.float;
            if (v == .integer) p99_threshold_pct = @as(f64, @floatFromInt(v.integer));
        }
        if (th.object.get("max_error_rate_pct")) |v| {
            if (v == .float) max_err_rate = v.float;
            if (v == .integer) max_err_rate = @as(f64, @floatFromInt(v.integer));
        }
    }

    // 匹配基线数值
    if (base_root.object.get("levels")) |levels| {
        var it = levels.object.iterator();
        while (it.next()) |entry| {
            const lvl = entry.value_ptr.*;
            if (lvl.object.get("qps")) |q| {
                const val = switch (q) {
                    .float => |f| f,
                    .integer => |int| @as(f64, @floatFromInt(int)),
                    else => 0.0,
                };
                if (val > base_qps) {
                    base_qps = val;
                    if (lvl.object.get("p99_ms")) |p| {
                        base_p99 = switch (p) {
                            .float => |f| f,
                            .integer => |int| @as(f64, @floatFromInt(int)),
                            else => 0.0,
                        };
                    }
                }
            }
        }
    }

    if (base_qps == 0.0) {
        if (base_root.object.get("qps")) |q| {
            base_qps = switch (q) {
                .float => |f| f,
                .integer => |int| @as(f64, @floatFromInt(int)),
                else => 0.0,
            };
        }
    }

    // Single-run baselines store latency as { "latency_ms": { "p99": N } };
    // read the same shape used for the current result so P99 regressions gate.
    if (base_p99 == 0.0) {
        if (base_root.object.get("latency_ms")) |lat| {
            if (lat.object.get("p99")) |p| {
                base_p99 = switch (p) {
                    .float => |f| f,
                    .integer => |int| @as(f64, @floatFromInt(int)),
                    else => 0.0,
                };
            }
        } else if (base_root.object.get("p99_ms")) |p| {
            base_p99 = switch (p) {
                .float => |f| f,
                .integer => |int| @as(f64, @floatFromInt(int)),
                else => 0.0,
            };
        }
    }

    const qps_diff_pct = if (base_qps > 0) ((cur_qps - base_qps) / base_qps) * 100.0 else 0.0;
    const p99_diff_pct = if (base_p99 > 0) ((cur_p99 - base_p99) / base_p99) * 100.0 else 0.0;

    // Fail-Closed 门禁判定规则
    const qps_pass = (base_qps == 0.0) or (qps_diff_pct >= -qps_threshold_pct);
    const p99_pass = (base_p99 == 0.0) or (p99_diff_pct <= p99_threshold_pct);
    const err_pass = cur_err_rate <= max_err_rate;
    const all_pass = qps_pass and p99_pass and err_pass;

    std.debug.print("====================================================================================\n", .{});
    std.debug.print("ZLBench Baseline Regression SLA Report (Fail-Closed Gate)\n", .{});
    std.debug.print("====================================================================================\n", .{});
    std.debug.print("Result File:   {s}\n", .{result_path});
    std.debug.print("Baseline File: {s}\n", .{baseline_path});
    std.debug.print("------------------------------------------------------------------------------------\n", .{});
    std.debug.print("{s:<15} | {s:<12} | {s:<12} | {s:<10} | {s:<12} | {s:<6}\n", .{
        "Metric",
        "Baseline",
        "Current",
        "Drift",
        "Threshold",
        "Verdict",
    });
    std.debug.print("------------------------------------------------------------------------------------\n", .{});

    // QPS 行
    var qps_b: [32]u8 = undefined;
    const b_qps_s = std.fmt.bufPrint(&qps_b, "{d:.2}", .{base_qps}) catch "N/A";
    var qps_c: [32]u8 = undefined;
    const c_qps_s = std.fmt.bufPrint(&qps_c, "{d:.2}", .{cur_qps}) catch "N/A";
    var qps_d: [32]u8 = undefined;
    const d_qps_s = std.fmt.bufPrint(&qps_d, "{s}{d:.2}%", .{ if (qps_diff_pct >= 0) "+" else "", qps_diff_pct }) catch "N/A";
    var qps_th: [32]u8 = undefined;
    const th_qps_s = std.fmt.bufPrint(&qps_th, ">= -{d:.1}%", .{qps_threshold_pct}) catch "N/A";

    std.debug.print("{s:<15} | {s:<12} | {s:<12} | {s:<10} | {s:<12} | {s:<6}\n", .{
        "QPS",
        b_qps_s,
        c_qps_s,
        d_qps_s,
        th_qps_s,
        if (qps_pass) "PASS" else "FAIL",
    });

    // P99 行
    var p99_b: [32]u8 = undefined;
    const b_p99_s = std.fmt.bufPrint(&p99_b, "{d:.2} ms", .{base_p99}) catch "N/A";
    var p99_c: [32]u8 = undefined;
    const c_p99_s = std.fmt.bufPrint(&p99_c, "{d:.2} ms", .{cur_p99}) catch "N/A";
    var p99_d: [32]u8 = undefined;
    const d_p99_s = std.fmt.bufPrint(&p99_d, "{s}{d:.2}%", .{ if (p99_diff_pct >= 0) "+" else "", p99_diff_pct }) catch "N/A";
    var p99_th: [32]u8 = undefined;
    const th_p99_s = std.fmt.bufPrint(&p99_th, "<= +{d:.1}%", .{p99_threshold_pct}) catch "N/A";

    std.debug.print("{s:<15} | {s:<12} | {s:<12} | {s:<10} | {s:<12} | {s:<6}\n", .{
        "P99 Latency",
        b_p99_s,
        c_p99_s,
        d_p99_s,
        th_p99_s,
        if (p99_pass) "PASS" else "FAIL",
    });

    // 错误率行
    var err_c: [32]u8 = undefined;
    const c_err_s = std.fmt.bufPrint(&err_c, "{d:.2}%", .{cur_err_rate}) catch "N/A";
    var err_th: [32]u8 = undefined;
    const th_err_s = std.fmt.bufPrint(&err_th, "<= {d:.2}%", .{max_err_rate}) catch "N/A";

    std.debug.print("{s:<15} | {s:<12} | {s:<12} | {s:<10} | {s:<12} | {s:<6}\n", .{
        "Error Rate",
        "0.00%",
        c_err_s,
        "-",
        th_err_s,
        if (err_pass) "PASS" else "FAIL",
    });

    std.debug.print("====================================================================================\n", .{});
    std.debug.print("Gate Verdict: {s}\n", .{if (all_pass) "PASS" else "FAIL"});

    if (!all_pass) std.process.exit(1);
}

fn captureBaseline(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 1) {
        std.debug.print("Error: 'baseline capture' requires a result JSON file path.\n", .{});
        std.debug.print("Usage: zlbench baseline capture <result.json> [-o baseline.json]\n", .{});
        std.process.exit(1);
    }
    const result_path = args[0];
    var out_path: []const u8 = "baseline.json";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-o") or std.mem.eql(u8, args[i], "--output")) {
            i += 1;
            if (i < args.len) out_path = args[i];
        }
    }

    const io = std.Io.Threaded.global_single_threaded.io();
    const content = std.Io.Dir.cwd().readFileAlloc(io, result_path, allocator, .limited(10 * 1024 * 1024)) catch |err| {
        std.debug.print("Error: cannot read result file '{s}': {}\n", .{ result_path, err });
        std.process.exit(1);
    };
    defer allocator.free(content);

    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = content }) catch |err| {
        std.debug.print("Error: cannot write baseline file '{s}': {}\n", .{ out_path, err });
        std.process.exit(1);
    };

    std.debug.print("[✓] Baseline captured from '{s}' and saved to '{s}'\n", .{ result_path, out_path });
}
