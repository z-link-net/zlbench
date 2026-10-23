const std = @import("std");

/// 配置 ngtcp2 链接与头文件路径（去除硬编码 /usr/local）：
/// 1) -Dngtcp2-prefix=<prefix> 指定安装前缀（默认 /usr/local）
/// 2) -Dngtcp2-lib=<path>      显式指定库文件（.a 或 .so）
/// 3) -Dstatic-ngtcp2=false    改用 linkSystemLibrary 搜索系统库（如发行版 libngtcp2-dev）
/// 头文件路径：<prefix>/include 优先，/usr/include 兜底，zlquic 绑定目录补充。
const Ngtcp2Config = struct {
    prefix: []const u8,
    lib_override: ?[]const u8,
    prefer_static: bool,
};

fn ngtcp2Config(b: *std.Build) Ngtcp2Config {
    return .{
        .prefix = b.option([]const u8, "ngtcp2-prefix", "ngtcp2 install prefix (default: /usr/local)") orelse "/usr/local",
        .lib_override = b.option([]const u8, "ngtcp2-lib", "Explicit path to libngtcp2 (.a or .so)"),
        .prefer_static = b.option(bool, "static-ngtcp2", "Link <prefix>/lib/libngtcp2.a (default: true)") orelse true,
    };
}

fn configureNgtcp2(b: *std.Build, mod: *std.Build.Module, cfg: Ngtcp2Config) void {
    if (cfg.lib_override) |p| {
        mod.addObjectFile(.{ .cwd_relative = p });
    } else if (cfg.prefer_static) {
        const p = std.fs.path.join(b.allocator, &.{ cfg.prefix, "lib", "libngtcp2.a" }) catch @panic("OOM");
        mod.addObjectFile(.{ .cwd_relative = p });
    } else {
        mod.addLibraryPath(.{ .cwd_relative = std.fs.path.join(b.allocator, &.{ cfg.prefix, "lib" }) catch @panic("OOM") });
        mod.linkSystemLibrary("ngtcp2", .{});
    }

    mod.addIncludePath(.{ .cwd_relative = std.fs.path.join(b.allocator, &.{ cfg.prefix, "include" }) catch @panic("OOM") });
    mod.addIncludePath(.{ .cwd_relative = "/usr/include" });
    mod.addIncludePath(b.path("../zlquic/src/engine/ngtcp2"));
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ngtcp2 = ngtcp2Config(b);

    // 版本单一来源：优先 -Dversion，否则默认 0.5.0（与 build.zig.zon 对齐）
    const version = b.option([]const u8, "version", "zlbench display version (default: 0.5.0)") orelse "0.5.0";
    const build_opts = b.addOptions();
    build_opts.addOption([]const u8, "version", version);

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
    bench_mod.addImport("build_options", build_opts.createModule());

    // 链接 OpenSSL 动态库 (目标机标准自带 libssl.so.3 / libcrypto.so.3)
    bench_mod.linkSystemLibrary("ssl", .{});
    bench_mod.linkSystemLibrary("crypto", .{});

    configureNgtcp2(b, bench_mod, ngtcp2);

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
    tests_mod.addImport("build_options", build_opts.createModule());
    tests_mod.linkSystemLibrary("ssl", .{});
    tests_mod.linkSystemLibrary("crypto", .{});

    configureNgtcp2(b, tests_mod, ngtcp2);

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
