const std = @import("std");

/// 从 build root 的 .git 读出当前提交（P3-1 可复现性）：报告里带 git sha，
/// 才能把"某次升级后 P99 变差"定位到具体提交。读不到就写 "unknown"，
/// 不回退到时间戳之类的伪值。`-Dgit-sha=` 可显式覆盖（CI 里常用）。
fn readSmallFile(alloc: std.mem.Allocator, path: []const u8) ?[]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(256)) catch null;
}

fn detectGitSha(b: *std.Build) []const u8 {
    if (b.option([]const u8, "git-sha", "Override embedded git commit sha")) |s| return s;
    const alloc = b.allocator;

    const head_text = readSmallFile(alloc, b.pathFromRoot(".git/HEAD")) orelse return "unknown";
    defer alloc.free(head_text);
    const head = std.mem.trim(u8, head_text, " \t\r\n");

    if (!std.mem.startsWith(u8, head, "ref: ")) {
        // detached HEAD：文件内容就是 sha
        return if (head.len >= 12) b.allocator.dupe(u8, head[0..12]) catch "unknown" else "unknown";
    }

    const ref_name = std.mem.trim(u8, head["ref: ".len..], " \t\r\n");
    // HEAD 里的 ref 路径相对于 .git/ 目录，不是 build root
    const ref_path = b.pathFromRoot(b.fmt(".git/{s}", .{ref_name}));
    if (readSmallFile(alloc, ref_path)) |ref_text| {
        defer alloc.free(ref_text);
        const sha = std.mem.trim(u8, ref_text, " \t\r\n");
        if (sha.len >= 12) return alloc.dupe(u8, sha[0..12]) catch "unknown";
    }

    // `git gc`/clone 之后 ref 常常只在 packed-refs 里（refs/heads/* 目录为空），
    // 只读 .git/refs/** 会把 sha 静默变成 unknown——即"报告看起来有版本号，其实是占位符"。
    if (readSmallFile(alloc, b.pathFromRoot(".git/packed-refs"))) |packed_txt| {
        defer alloc.free(packed_txt);
        var it = std.mem.splitScalar(u8, packed_txt, '\n');
        while (it.next()) |line| {
            if (line.len == 0 or line[0] == '#' or line[0] == '^') continue;
            const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const name = std.mem.trim(u8, line[sp + 1 ..], " \t\r\n");
            if (!std.mem.eql(u8, name, ref_name)) continue;
            const sha = line[0..sp];
            if (sha.len >= 12) return alloc.dupe(u8, sha[0..12]) catch "unknown";
        }
    }
    return "unknown";
}

fn pathReadable(path: []const u8) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.accessAbsolute(io, path, .{ .read = true }) catch return false;
    return true;
}

fn probeOpenSsl() void {
    const headers = [_][]const u8{ "/usr/include/openssl/ssl.h", "/usr/local/include/openssl/ssl.h" };
    for (headers) |h| {
        if (pathReadable(h)) return;
    }
    std.debug.print(
        \\
        \\build.zig: 找不到 OpenSSL 头文件（openssl/ssl.h）
        \\  H1/H2/WebSocket/gRPC 的 TLS 都依赖系统 OpenSSL 3.x：
        \\    sudo apt install libssl-dev        # Debian/Ubuntu
        \\    sudo dnf install openssl-devel     # RHEL/Fedora
        \\
    , .{});
    @panic("openssl headers not found");
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    probeOpenSsl();

    // 版本单一来源：优先 -Dversion，否则默认 0.5.0（与 build.zig.zon 对齐）
    const version = b.option([]const u8, "version", "zlbench display version (default: 0.5.0)") orelse "0.5.0";
    const git_sha = detectGitSha(b);
    // 可选子系统：默认全开（全功能构建）；自定义裁剪由用户显式关闭，例如
    // `zig build -Dwebui=false -Dagent=false -Dorchestrator=false` 得到最小构建。
    const enable_webui = b.option(bool, "webui", "Build the web UI subcommand (default: true)") orelse true;
    const enable_agent = b.option(bool, "agent", "Build the agent daemon subcommand (default: true)") orelse true;
    const enable_orchestrator = b.option(bool, "orchestrator", "Build the cluster orchestrator subcommand (default: true)") orelse true;
    const build_opts = b.addOptions();
    build_opts.addOption([]const u8, "version", version);
    build_opts.addOption([]const u8, "git_sha", git_sha);
    build_opts.addOption(bool, "webui", enable_webui);
    build_opts.addOption(bool, "agent", enable_agent);
    build_opts.addOption(bool, "orchestrator", enable_orchestrator);

    // 依赖 zlcore (posix backend) 与 zlquic (pure Zig native engine，零 ngtcp2 依赖)
    const Backend = enum { posix, zlstack };
    const zlcore_dep = b.dependency("zlcore", .{
        .target = target,
        .optimize = optimize,
        .backend = @as(Backend, .posix),
        .engine = "native",
    });

    const zlquic_dep = b.dependency("zlquic", .{
        .target = target,
        .optimize = optimize,
        .engine = "native",
        .@"native-tracked-packets" = 64,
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

    const unit_tests = b.addTest(.{
        .root_module = tests_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run zlbench unit tests");

    const style_check = b.addSystemCommand(&.{ "python3", "zlstack-abi/tools/workspace/check_style.py", "--workspace-root", ".", "--project", "zlbench" });
    style_check.setCwd(b.path(".."));
    test_step.dependOn(&style_check.step);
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
