# 23 · 代码约定与贡献指南

> 本文面向 zlbench 的贡献者与维护者，描述代码约定、Zig 0.16 注意事项、
> 测试规范与 PR 审查清单。架构与模块职责见 [架构总览](01-architecture.md)。
> 通用命名/注释/错误处理/日志/测试写法见跨仓基线 [docs/coding-conventions.md](../../../docs/coding-conventions.md)；
> 本文只保留 zlbench 特有约定（零分配、comptime、JSON stdout 等）。

---

## 1. 代码约定

### 1.1 零外部运行时依赖

- 产品二进制**零 Python / Shell 依赖**
- `scripts/` 与 `ci/` 仅测试/流水线用途，不参与运行时
- 静态链接 OpenSSL（H1/H2/WS/gRPC 的 TLS）

### 1.2 零分配优先

热路径（头编解码、直方图、渲染、引擎事件循环）尽量使用栈/固定缓冲：

```zig
// ✅ 好：栈固定缓冲
var buf: [4096]u8 = undefined;
const n = try hpack.encode(&buf, headers);

// ❌ 坏：热路径堆分配
const buf = try allocator.alloc(u8, 4096);
defer allocator.free(buf);
```

### 1.3 comptime 特化

用 `anytype` 在编译期消除协议分派开销：

```zig
// ✅ 好：comptime 特化，零运行时间接调用
pub fn maintain(comptime Conn: type, conn: *Conn, now: u64) void { ... }

// ❌ 坏：虚表 + 运行时间接调用
pub fn maintain(conn: *anyopaque, now: u64) void { ... }
```

### 1.4 fail-closed

不确定/越界/未实现一律**显式失败**：

```zig
// ✅ 好：显式拒绝
if (allow_mldsa and ca_file == null) {
    return error.MlDsaRequiresCaFile;
}

// ❌ 坏：静默忽略
if (allow_mldsa and ca_file == null) {
    // ignore
}
```

### 1.5 FutexMutex（WebUI 跨线程互斥）

WebUI 控制面用基于 Linux futex 的 `FutexMutex`（`webui/futex.zig`），
替代早期的 `SpinLock`：

```zig
pub const FutexMutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    // 0 = unlocked, 1 = locked (fast path), 2 = locked + contended

    pub fn lock(self: *FutexMutex) void {
        // 快速路径：cmpxchg 0→1，无争用直接返回
        if (self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) return;
        // 慢路径：短自旋 32 次 → futex WAIT 睡眠
        ...
    }

    pub fn unlock(self: *FutexMutex) void {
        const prev = self.state.swap(0, .release);
        if (prev == 2) { // 有等待者 → futex WAKE 唤醒一个
            _ = std.os.linux.futex(..., .{ .cmd = .WAKE, .private = true }, 1, ...);
        }
    }
};
```

**设计理由**：锁竞争时线程睡眠而非自旋，高并发 API 请求下避免 CPU 空转；
临界区短时仍走快速路径无系统调用开销。

**Zig 0.16 futex 调用要点**：
- 需构造 `FUTEX_OP` packed struct：`.{ .cmd = .WAIT, .private = true }`
- `futex_param4` union：`.{ .timeout = null }`
- `private = true` 等价 `FUTEX_PRIVATE_FLAG`，内核知道无跨进程共享

### 1.6 诚实标注

实验性能力在代码与文档**双重明示**：

- H3：`[EXPERIMENTAL]`，不纳入硬门禁
- transaction：`[EXPERIMENTAL]`，多步串联未接入执行引擎
- 分布式聚合分位：近似，非精确重算（源码注释明示）

---

## 2. Zig 0.16 注意事项

zlbench 使用 Zig `0.16.0`（`build.zig.zon` 的 `minimum_zig_version`）。

### 2.1 IO 变更

```zig
// Zig 0.16: std.Io.Threaded.global_single_threaded.io()
const io = std.Io.Threaded.global_single_threaded.io();
const content = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(256));

// 旧: std.fs.cwd().readFileAlloc(alloc, path, 256)
```

### 2.2 std.crypto 变更

```zig
// ✅ Zig 0.16
const Ghash = std.crypto.Ghash;
const ctr = std.crypto.core.modes.ctr;
const timing_safe = std.crypto.timing_safe; // .eql 函数

// ❌ 旧 API
const Ghash = std.crypto.ghash.Ghash;
const timingSafeEql = std.crypto.utils.timingSafeEql;
```

### 2.3 pub usingnamespace 限制

```zig
// ❌ 文件顶层不可用
pub usingnamespace @import("other.zig");

// ✅ 逐个 re-export
pub const encryptRecord = @import("tls_record.zig").encryptRecord;
pub const processClientHello = @import("tls_handshake.zig").processClientHello;
```

### 2.4 数组初始化

```zig
// ✅ 重复元素数组
var arr = [_]DynEntry{.{ .name = "", .value = "" }} ** MAX_ENTRIES;

// ❌ 非法语法
var arr = [_]DynEntry{.{}} * MAX_ENTRIES;
```

### 2.5 AEAD 参数

```zig
// ✅ key 和 tag 参数需要值类型
const key_val: [16]u8 = key.*;
aead.encrypt(&out, tag_buf, plaintext, nonce, key_val, ad);

// ❌ 传指针
aead.encrypt(&out, &tag, plaintext, nonce, &key, ad);
```

### 2.6 X25519

```zig
// ✅ Zig 0.16：generateDeterministic（需要 std.Io）
const kp = X25519.KeyPair.generateDeterministic(seed, io);

// ❌ 旧 API
const kp = X25519.KeyPair.generate(seed);
```

### 2.7 hkdfExpandLabel

```zig
// ✅ len 参数是 comptime
const secret = hkdfExpandLabel("tls13 c hs traffic", comptime_len, ...);

// ❌ 运行时 len
const secret = hkdfExpandLabel("tls13 c hs traffic", dynamic_len, ...);
```

### 2.8 test summary 判读

```bash
# Zig 0.16 偶见打印 "failed command" 但用例实际全通过
# ✅ 以 test summary 与退出码为准
zig build test --summary all
# "All 148 tests passed" → ✅
# 退出码 0 → ✅
```

---

## 3. 测试规范

### 3.1 单元测试

- 每个模块文件内含 `test "..."` 块
- **新增 `.zig` 文件必须在 `main.zig` 的 `test` 块中 `@import`**，否则其 test 不会被收集
- `zig build test` 以 `src/main.zig` 为根编译

### 3.2 集成测试

`src/tests/integration_test.zig`：在 `zig build test` 中启动 mock HTTP/1 服务端线程，
用 `runner.runEngine` 发起 0.5s 短时压测，验证 `requests_completed > 0`。

### 3.3 CI 门禁脚本

| 脚本 | 覆盖 | 依赖 |
|:---|:---|:---|
| `test_cli_gate.py` | CLI 参数/退出码 | python3 |
| `test_integration.sh` | HTTP/2 端到端 | nginx, curl |
| `test_h1_keepalive_close.sh` | H1 keep-alive | nginx, curl |
| `test_controlplane_security.sh` | 控制面安全 | curl |
| `test_exporters.sh` | 导出器转义 | python3 |
| `test_release_smoke.sh` | Release 冒烟 | — |
| `h3_interop_smoke.sh` | H3 互操作 | python3, aioquic（不入门禁） |

### 3.4 测试编写原则

```zig
// ✅ 测试名描述行为
test "interpolateTemplate replaces {{uuid()}} with 36-char string" { ... }

// ✅ 测试 fail-closed 路径
test "interpolateTemplate rejects undefined variable" {
    try std.testing.expectError(error.UndefinedTemplateVariable, ...);
}

// ✅ 测试边界条件
test "bucketIndex returns 0 for <100us" { ... }
test "bucketIndex returns max for >=30s" { ... }
```

---

## 4. PR 审查清单

提交 PR 前自检：

### 4.1 代码质量

- [ ] 零外部运行时依赖（`scripts/`/`ci/` 除外）
- [ ] 热路径零堆分配（或注释说明为何不可）
- [ ] fail-closed：未实现/越界/不确定显式失败
- [ ] 诚实标注：实验性/近似口径在代码注释中明示
- [ ] 错误消息可定位（含修复建议/上下文）

### 4.2 测试

- [ ] 新增/修改功能有 `test` 块
- [ ] 新增 `.zig` 文件已在 `main.zig` 的 `test` 块中 `@import`
- [ ] `zig build test --summary all` 全绿
- [ ] 相关 CI 门禁脚本通过

### 4.3 文档

- [ ] 新增 CLI 参数 → 更新 [CLI 参考](03-cli-reference.md)
- [ ] 新增配置段 → 更新 [配置参考](13-config-reference.md)
- [ ] 新增场景 → 更新 [场景编排](05-scenarios.md)
- [ ] 新增协议引擎 → 更新 [协议引擎](04-protocols.md)
- [ ] 新增实验特性 → 更新 [已知限制](12-known-limitations.md)
- [ ] 新增术语 → 更新 [术语表](16-glossary.md)

### 4.4 安全

- [ ] 控制面端点有鉴权
- [ ] 用户可控输入做了转义（CSV/HTML/XML）
- [ ] shell 命令注入防护（`isSafeUrlForShell`）
- [ ] 目标白名单校验（`checkTarget`）
- [ ] 常量时间令牌比较（`tokenEquals`）

### 4.5 可复现

- [ ] 报告包含 `run_id`/`git_sha`/环境元数据
- [ ] 随机种子可通过 `--seed` 控制
- [ ] 区间分位（非累积分位）
- [ ] 客户端饱和检测覆盖

---

## 5. 文件级模块索引

| 目录 | 文件 | 职责 |
|:---|:---|:---|
| `src/` | `main.zig` | 入口、模块聚合、子命令分发、报表落盘 |
| | `cli.zig` | 统一参数解析、URL 解析、协议枚举 |
| | `signals.zig` | SIGINT/SIGTERM 原子置位 |
| `src/engine/` | `conn_fsm.zig` | H1/H2/H3 共用连接原语 |
| | `worker.zig` | Worker 线程主体 |
| | `http1.zig` + `http1/` | HTTP/1.1 引擎 |
| | `http2.zig` + `http2/` | HTTP/2 引擎 |
| | `http3.zig` + `http3/` | HTTP/3 引擎（实验性） |
| | `websocket.zig` | WebSocket 引擎 |
| | `grpc.zig` | gRPC 引擎 |
| | `csys.zig` | C 系统调用薄封装 |
| `src/proto/` | `address.zig` | IPv4/IPv6 双栈解析 |
| | `hpack.zig` | HPACK 编解码 |
| | `qpack.zig` | QPACK 静态表 |
| | `qpack_dyn.zig` | QPACK 动态表 |
| | `protobuf.zig` | Protobuf 编解码 |
| | `websocket_frame.zig` | WebSocket 帧编解码 |
| | `quic_client_tls.zig` | QUIC TLS 1.3 |
| | `http_request.zig` | 控制面请求读取 |
| `src/scenarios/` | `runner.zig` | 统一执行抽象 |
| | `ladder.zig` | 阶梯扫描 |
| | `soak.zig` | 长稳浸泡 |
| | `baseline.zig` | 基线对比 |
| | `adaptive.zig` | 闭环拐点探测 |
| | `capacity.zig` | 连接容量分级 |
| | `chaos.zig` | 混沌注入 |
| | `transaction.zig` | 事务链（原型） |
| | `template.zig` | 动态模板渲染 |
| `src/stats/` | `metrics.zig` | 直方图、WorkerMetrics、聚合 |
| | `ddsketch.zig` | DDSketch 摘要 |
| | `environ.zig` | 环境元数据 |
| | `procsample.zig` | /proc 采样 |
| | `saturation.zig` | 客户端饱和检测 |
| | `time.zig` | 时间原语 |
| `src/report/` | `report.zig` | 报表编排入口 |
| | `html.zig` | HTML 报表 |
| | `markdown.zig` | Markdown 摘要 |
| | `prometheus.zig` | Prometheus/Grafana |
| | `csv.zig` | CSV/JUnit XML |
| | `timeseries.zig` | 区间时序 |
| `src/orchestrator/` | `cluster.zig` | 集群协同 |
| | `agent_cluster.zig` | Agent 模式编排 |
| | `remote_exec.zig` | 远程执行原语 |
| `src/config/` | `config.zig` | 配置结构/校验 |
| | `toml.zig` | TOML 解析器 |
| `src/webui/` | `webui.zig` | façade |
| | `routes.zig` | HTTP 路由（集群/状态/WS/提交） |
| | `routes_jobs.zig` | Job 列表/详情/证据/导出 |
| | `routes_dispatch.zig` | 连接读取/鉴权/路径分发 |
| | `jobs.zig` | 任务状态机 |
| | `job_store.zig` | 任务落盘 |
| | `http_util.zig` | 收分片/鉴权/响应 |
| | `futex.zig` | futex 互斥量 |
| | `static.zig` | 嵌入式 SPA |
| `src/security/` | `guard.zig` | 白名单/SSRF/注入防护 |
| `src/agent/` | `agent.zig` | Agent Daemon |
| `src/doctor/` | `doctor.zig` | 环境诊断 |
| `src/tests/` | `integration_test.zig` | 集成测试 |

---

## 6. 常见错误模式（反模式）

### 6.1 静默吞错误

```zig
// ❌
_ = doSomething() catch {};

// ✅
doSomething() catch |err| {
    std.log.err("doSomething failed: {s}", .{@errorName(err)});
};
```

### 6.2 累积分位

```zig
// ❌ 从启动到现在的累积直方图
const p99 = hist.percentile(0.99);

// ✅ 区间分位（相邻快照相减）
const interval = HistogramSnapshot.intervalFrom(cur, prev);
const p99 = interval.percentile(0.99);
```

### 6.3 热路径日志风暴

```zig
// ❌ 每个包都打 warn
std.log.warn("packet dropped", .{});

// ✅ 降级为 debug，或加频率控制
std.log.debug("packet dropped", .{});
```

### 6.4 orelse unreachable

```zig
// ❌ 运行期不可达
const kind = conn.staged_kind orelse unreachable;

// ✅ 显式处理
const kind = conn.staged_kind orelse {
    std.log.err("missing staged_kind", .{});
    return;
};
```

### 6.5 JSON 输出到错误的通道

```zig
// ❌ JSON 输出到 stderr，CI 用 2>/dev/null 会丢
std.debug.print("{{\"qps\":{d}}}\n", .{qps});

// ✅ JSON 输出到 stdout
metrics.printStdout("{{\"qps\":{d}}}\n", .{qps});
// 或
metrics.writeStdout(json_bytes);
```

### 6.6 热路径用 SpinLock 导致 CPU 空转

```zig
// ❌ 高并发下自旋锁浪费 CPU
while (lock_flag.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {}

// ✅ 用 FutexMutex，竞争时睡眠
futex_mutex.lock();
defer futex_mutex.unlock();
```

---

## 相关页面

- 架构与模块职责 → [架构总览](01-architecture.md)
- 开发、构建与测试 → [开发、构建与测试](18-development-testing.md)
- 排障 → [排障与 FAQ](14-troubleshooting-faq.md)
- Zig 0.16 注意事项 → 仓库 `.planning/` 目录下的工程记录
