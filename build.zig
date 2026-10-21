const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 依赖 zlcore (posix backend, 不需要 AF_XDP/zlstack 驱动，压机标准 Linux 协议栈)
    const Backend = enum { posix, zlstack };
    const zlcore_dep = b.dependency("zlcore", .{
        .target = target,
        .optimize = optimize,
        .backend = @as(Backend, .posix),
    });

    // 依赖 zlquic (hybrid 引擎: ngtcp2 + crypto)
    const zlquic_dep = b.dependency("zlquic", .{
        .target = target,
        .optimize = optimize,
        .engine = "hybrid",
    });

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    bench_mod.addImport("zlcore", zlcore_dep.module("zlcore"));
    bench_mod.addImport("zlquic", zlquic_dep.module("zlquic"));

    // 链接 OpenSSL 动态库 (目标机标准自带 libssl.so.3 / libcrypto.so.3)
    bench_mod.linkSystemLibrary("ssl", .{});
    bench_mod.linkSystemLibrary("crypto", .{});

    const static_ngtcp2 = b.option(bool, "static-ngtcp2", "Statically link libngtcp2.a") orelse true;
    const static_ngtcp2_path = "/usr/local/lib/libngtcp2.a";

    if (static_ngtcp2) {
        bench_mod.addObjectFile(.{ .cwd_relative = static_ngtcp2_path });
    } else {
        bench_mod.linkSystemLibrary("ngtcp2", .{});
    }

    // 包含 ngtcp2 v1.25.0 头文件路径（优先 /usr/local，回退 /usr）
    bench_mod.addIncludePath(.{ .cwd_relative = "/usr/local/include" });
    bench_mod.addIncludePath(.{ .cwd_relative = "/usr/include" });
    bench_mod.addIncludePath(b.path("../zlquic/src/engine/ngtcp2"));

    const exe = b.addExecutable(.{
        .name = "zlbench",
        .root_module = bench_mod,
    });

    b.installArtifact(exe);

    // 单元测试
    const tests_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    tests_mod.addImport("zlcore", zlcore_dep.module("zlcore"));
    tests_mod.addImport("zlquic", zlquic_dep.module("zlquic"));
    tests_mod.linkSystemLibrary("ssl", .{});
    tests_mod.linkSystemLibrary("crypto", .{});
    if (static_ngtcp2) {
        tests_mod.addObjectFile(.{ .cwd_relative = static_ngtcp2_path });
    } else {
        tests_mod.linkSystemLibrary("ngtcp2", .{});
    }
    tests_mod.addIncludePath(.{ .cwd_relative = "/usr/local/include" });
    tests_mod.addIncludePath(.{ .cwd_relative = "/usr/include" });
    tests_mod.addIncludePath(b.path("../zlquic/src/engine/ngtcp2"));

    const unit_tests = b.addTest(.{
        .root_module = tests_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run zlbench unit tests");
    test_step.dependOn(&run_unit_tests.step);

    // 运行命令
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Run zlbench");
    run_step.dependOn(&run_cmd.step);
}
