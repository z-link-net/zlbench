# 18 · 开发、构建与测试

本地构建、跑单测与门禁脚本，以及扩展点落在哪些文件。产品用法见 [快速上手](02-quickstart.md)，
模块职责见 [架构总览](01-architecture.md) §2。

## 1. 工具链与依赖

| 依赖 | 版本 / 说明 |
|:---|:---|
| Zig | `0.16.0`（`build.zig.zon` 的 `minimum_zig_version`） |
| OpenSSL | 3.x（`libssl`/`libcrypto`，H1/H2/WS/gRPC 的 TLS；用 `linkSystemLibrary` 动态链接） |
| zlcore / zlquic | 仓库内依赖，`build.zig.zon` 声明；zlquic 以 `engine = "native"` 接入，不需要 ngtcp2 |

## 2. 构建

```bash
zig build                     # 默认 Debug（standardOptimizeOption 未设 preferred）→ zig-out/bin/zlbench
zig build -Doptimize=ReleaseFast   # 发布用优化级别
zig build run -- run -c 100 -d 10s https://127.0.0.1:8443/   # 编译后直接运行并透传参数
```

`build.zig` 暴露的编译选项（`b.option`）：

| 选项 | 默认 | 作用 |
|:---|:---|:---|
| `-Dversion=` | `0.5.0` | 嵌入显示版本 |
| `-Dgit-sha=` | 自动读 `.git` | 覆盖嵌入的 commit sha；非 git 环境需显式注入（否则为 `unknown`） |
| `-Dwebui=` / `-Dagent=` / `-Dorchestrator=` | `true` | 是否编入对应子命令 |
| `-Dtarget=` / `-Doptimize=` | 标准 | Zig 内置目标/优化级别 |

- 可执行目标名 `zlbench`（`addExecutable`，`root_module = bench_mod`），`installArtifact` 装到 `zig-out/bin/`；
  构建期缺 OpenSSL 头文件时打印修复提示，见 [排障与 FAQ](14-troubleshooting-faq.md) §1。

## 3. 测试

### 单元测试

```bash
zig build test
```

- `test` 步骤（`addTest`）以 `src/main.zig` 为根编译一份测试模块。`main.zig` 通过
  `pub const xxx = @import(...)` 与 `_ = @import(...)` 把各子系统拉入，因此各文件内的
  `test "..."` 块都参与编译运行。新增 `.zig` 要在 `main.zig` 里 import，否则其 test 不被收集。
- 集成用例：`src/tests/integration_test.zig`（可能需要本地回环服务）。

Zig 0.16 下 `zig build test` 偶见打印 `failed command`，而用例实际全部通过。判定以 test
summary（`All N tests passed` 或失败计数）与退出码为准，不看单行命令回显。

### 门禁 / 回归脚本

`scripts/` 仅测试用途，不参与运行时。

| 脚本 | 覆盖 |
|:---|:---|
| `test_cli_gate.py` | CLI 参数/退出码门禁 |
| `test_integration.sh` | 端到端集成 |
| `test_h1_keepalive_close.sh` | H1 keep-alive 关闭语义 |
| `test_controlplane_security.sh` | 控制面鉴权/白名单/SSRF/413 |
| `test_exporters.sh` | CSV/JUnit/Markdown/Prometheus 转义回归 |
| `test_release_smoke.sh` | 发布冒烟 |
| `h3_interop_smoke.sh` + `h3_aioquic_server.py` | HTTP/3 与 aioquic 互操作（需 Python，不入门禁） |
| `install_zlbench_units.sh` | systemd 单元安装（见 [部署](11-deployment.md)） |

`ci/` 目录已移除；CI 集成请由流水线直接调用 `POST /api/v1/benchmark`。本仓库自身流水线见
[CI/CD 集成](10-cicd-integration.md) §8。

## 4. 扩展点：改哪里

### 协议引擎

1. 连接生命周期原语复用 `engine/conn_fsm.zig`（建链、退避、TLS、静默超时，comptime `anytype` 零开销特化）。
2. 帧/头编解码放 `proto/`（如 `hpack.zig`/`qpack.zig`/`protobuf.zig`），优先无堆分配。
3. 引擎实现放 `engine/<proto>.zig`，由 `worker.zig` 调度，`cli.zig` 的 `parseArgs` 与协议
   选择接线，`main.zig` 聚合模块。
4. 新协议守住 fail-closed：无法验证或未实现的特性显式报错，不静默忽略。

### 场景

1. 场景实现放 `scenarios/`（参照 `ladder.zig`/`soak.zig`），复用 `scenarios/runner.zig` 的统一执行抽象。
2. 新增 CLI 子命令改 `cli.zig`；新增配置段改 `config/config.zig`（结构体 + 默认值 +
   校验 + 错误集），并同步 [配置参考](13-config-reference.md)。
3. 需要动态请求值（UUID/序号/会话变量）用 `scenarios/template.zig`，见
   [动态请求模板](17-request-templating.md)。

### 文件级模块索引

| 目录 | 文件（职责） |
|:---|:---|
| `src/` | `main.zig`（入口/分发）、`lib.zig`（聚合导出）、`cli.zig`/`cli_args.zig`/`cli_parse.zig`/`cli_help.zig`（参数与帮助）、`signals.zig`、`os_paths.zig`、`swallowed.zig` |
| `src/engine/` | `conn_fsm.zig`（共用连接原语）、`worker.zig`、`http1.zig` + `http1/`、`http2.zig` + `http2/`、`http3.zig` + `http3/`、`websocket.zig`、`grpc.zig`、`csys.zig` |
| `src/proto/` | `address.zig`、`http_request.zig`、`hpack.zig`、`qpack.zig`、`qpack_dyn.zig`、`protobuf.zig`、`quic_client_tls.zig`、`quic_peer_verify.zig`、`websocket_frame.zig` |
| `src/scenarios/` | `runner.zig`（`runEngine` 统一执行抽象，`run` 入口）、`ladder/soak/baseline/adaptive/capacity/chaos/transaction`、`template.zig` |
| `src/stats/` | `metrics.zig`（再导出）、`metrics_types.zig`（`LatencyHistogram`/`HistogramSnapshot`）、`metrics_worker.zig`、`metrics_aggregate.zig`、`stdout.zig`、`ddsketch.zig`、`saturation.zig`、`environ.zig`、`proc_sample.zig`、`affinity.zig`、`time.zig` |
| `src/report/` | `report.zig`（含 Grafana 模板）、`html.zig`、`markdown.zig`、`prometheus.zig`、`csv.zig`、`timeseries.zig` |
| `src/orchestrator/` | `cluster.zig`、`cluster_agent/deploy/start/live/result/types/worker/worker_exec.zig`、`cluster_manager.zig`、`remote_args.zig`、`remote_exec.zig` |
| `src/config/` | `config.zig`（结构/校验/endpoint 展开）、`toml.zig`（解析器）、`zlbench.toml.template`（init 模板） |
| `src/webui/` | `webui.zig`（门面）、`routes_dispatch.zig`、`routes.zig`、`routes_jobs.zig`、`jobs.zig`、`job_spec.zig`、`job_store.zig`、`live_aggregate.zig`、`preflight.zig`、`soak_report.zig`、`cli_import.zig`、`http_util.zig`、`static.zig`、`futex.zig`、`assets/` |
| `src/security/` | `guard.zig`（白名单/SSRF/注入防护） |
| `src/agent/` | `agent.zig`、`agent_rpc.zig`、`agent_http.zig`、`agent_task.zig`、`agent_task_spec.zig`、`agent_lifecycle.zig`、`agent_state.zig`、`sample_spool.zig` |
| `src/doctor/` | `doctor.zig`（环境诊断） |
| `src/tests/` | `integration_test.zig` |

## 5. 代码约定

- 零外部脚本：运行期不依赖 Python/Shell，`scripts/`、`ci/` 只在测试与流水线阶段使用。
- 零分配优先：热路径（头编解码、直方图、渲染）用栈或固定缓冲，避免运行期堆分配。
- comptime 特化：用 `anytype` 在编译期消除协议分派开销（`conn_fsm`）。
- fail-closed：不确定、越界、未实现一律显式失败（见 [安全姿态](09-security.md)、
  [术语表](16-glossary.md)）。
- 可复现：新运行保留 `run_id`/`git_sha`/环境元数据口径（见 [度量](07-metrics-measurement.md) §8）。

## 相关页面

- 架构与模块职责 → [架构总览](01-architecture.md)
- 快速上手（用户视角安装/命令） → [快速上手](02-quickstart.md)
- 依赖与构建管线细节 → [架构总览](01-architecture.md) §6
- 构建失败排查 → [排障与 FAQ](14-troubleshooting-faq.md) §1
