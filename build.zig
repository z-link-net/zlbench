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

/// 依赖探测（b5g）：缺库时链接器只会甩一句 "unable to open .../libngtcp2.a"，
/// 新人往往先去翻 zlquic 源码。这里在配置期就探测并把三种修法直接打出来。
fn pathReadable(path: []const u8) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.accessAbsolute(io, path, .{ .read = true }) catch return false;
    return true;
}

fn joinPath(b: *std.Build, parts: []const []const u8) []const u8 {
    return std.fs.path.join(b.allocator, parts) catch @panic("OOM");
}

fn probeNgtcp2Library(b: *std.Build, cfg: Ngtcp2Config) void {
    const candidates: []const []const u8 = if (cfg.lib_override) |p|
        &.{p}
    else if (cfg.prefer_static)
        &.{joinPath(b, &.{ cfg.prefix, "lib", "libngtcp2.a" })}
    else
        &.{ joinPath(b, &.{ cfg.prefix, "lib", "libngtcp2.so" }), joinPath(b, &.{ cfg.prefix, "lib", "libngtcp2.so.1" }) };

    for (candidates) |path| {
        if (pathReadable(path)) return;
    }
    std.debug.print(
        \\
        \\build.zig: 找不到 ngtcp2 库（已尝试：{s}）
        \\  HTTP/3 (QUIC) 引擎需要 ngtcp2；H1/H2/WebSocket/gRPC 不需要，但同一二进制会一起链接。
        \\  三种修法任选其一：
        \\    1) 从源码装到默认前缀：./configure --prefix=/usr/local --enable-static --disable-shared && sudo make install
        \\    2) 指定现成库：zig build -Dngtcp2-lib=/path/to/libngtcp2.a
        \\    3) 用发行版包：sudo apt install libngtcp2-dev && zig build -Dstatic-ngtcp2=false
        \\
    , .{candidates[0]});
    @panic("ngtcp2 library not found");
}

fn probeNgtcp2Headers(b: *std.Build, cfg: Ngtcp2Config) void {
    const dirs = [_][]const u8{
        joinPath(b, &.{ cfg.prefix, "include" }),
        "/usr/include",
        "/usr/local/include",
    };
    for (dirs) |dir| {
        if (pathReadable(joinPath(b, &.{ dir, "ngtcp2", "ngtcp2.h" }))) return;
    }
    std.debug.print(
        \\
        \\build.zig: 找不到 ngtcp2 头文件 ngtcp2/ngtcp2.h（已检查 <prefix>/include、/usr/include、/usr/local/include）
        \\  与库文件同理：源码安装会带上；发行版包请装 libngtcp2-dev 或 libngtcp2-crypto-openssl-dev。
        \\  自定义前缀：zig build -Dngtcp2-prefix=/your/prefix
        \\
    , .{});
    @panic("ngtcp2 headers not found");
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
    // 配置期探测：把"缺依赖"从链接期的天书变成一句人话 + 具体命令
    probeOpenSsl();
    probeNgtcp2Library(b, ngtcp2);
    probeNgtcp2Headers(b, ngtcp2);

    // 版本单一来源：优先 -Dversion，否则默认 0.5.0（与 build.zig.zon 对齐）
    const version = b.option([]const u8, "version", "zlbench display version (default: 0.5.0)") orelse "0.5.0";
    const git_sha = detectGitSha(b);
    const build_opts = b.addOptions();
    build_opts.addOption([]const u8, "version", version);
    build_opts.addOption([]const u8, "git_sha", git_sha);

    // 依赖 zlcore (posix backend, 不需要 AF_XDP/zlstack 驱动，压机标准 Linux 协议栈)
    // 引擎取值与下方 zlquic 依赖一致（hybrid）：zlcore 内部也引用 zlquic，
    // 同一编译图内两侧必须同一取值，否则 zlquic 会被实例化为两个不同根模块。
    const Backend = enum { posix, zlstack };
    const zlcore_dep = b.dependency("zlcore", .{
        .target = target,
        .optimize = optimize,
        .backend = @as(Backend, .posix),
        .engine = "hybrid",
    });

    // 依赖 zlquic (hybrid 引擎: ngtcp2 + crypto)
    // zlbench 的 HTTP/3 压测引擎直接建在 ngtcp2 C 绑定上（engine/http3*），
    // 必须显式固定 hybrid；zlquic 默认已是 native，不能依赖默认值。
    const zlquic_dep = b.dependency("zlquic", .{
        .target = target,
        .optimize = optimize,
        .engine = "hybrid",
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
