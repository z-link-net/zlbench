# 01 · 架构总览

zlbench 是**单二进制、纯 Zig 原生**的多协议压测平台。本文描述源码分层、模块职责、
依赖方向与构建管线。设计核心口径：**运行时零外部脚本依赖**、**零分配事件驱动热路径**、
**测量结论可复现/可判定/可识别天花板**。

---

## 1. 分层模型

平台代码全部位于 `src/`，按职责分为 10 个层。依赖方向自下而上，禁止反向依赖
（WebUI 层尤其严格，见 §4）。

```
                    ┌─────────────────────────────────────────┐
   入口 & 控制面     │ main.zig  cli.zig  signals.zig          │
                    ├─────────────────────────────────────────┤
   场景编排         │ scenarios/  (run/ladder/soak/baseline/   │
                    │  adaptive/capacity/chaos/transaction)    │
                    ├─────────────────────────────────────────┤
   执行抽象         │ scenarios/runner.zig（多协议路由 + Worker │
                    │  线程管理 + 时序/采样/饱和 + WS/gRPC    │
                    │  多线程池）                               │
                    ├─────────────────────────────────────────┤
   协议引擎         │ engine/ (http1/http2/http3/websocket/     │
                    │  grpc + conn_fsm + worker)               │
                    ├─────────────────────────────────────────┤
   协议编解码       │ proto/ (address/hpack/qpack/qpack_dyn/    │
                    │  protobuf/websocket_frame/quic_client_tls)│
                    ├─────────────────────────────────────────┤
   度量统计         │ stats/ (metrics·含LatencyHistogram/      │
                    │  ddsketch/environ/procsample/saturation/  │
                    │  time)                                    │
                    ├─────────────────────────────────────────┤
   分布式编排       │ orchestrator/ (cluster/remote_exec/        │
                    │  agent_cluster)      agent/ (agent.zig)    │
                    ├─────────────────────────────────────────┤
   报表输出         │ report/ (html/markdown/prometheus/csv/     │
                    │  timeseries/report)                        │
                    ├─────────────────────────────────────────┤
   配置 & 诊断      │ config/ (toml/config)   doctor/ (doctor)   │
                    ├─────────────────────────────────────────┤
   安全 & Web 控制台 │ security/ (guard)      webui/ (routes/jobs/│
                    │  job_store/http_util/futex/static)        │
                    └─────────────────────────────────────────┘
```

---

## 2. 模块职责速查

| 目录 | 职责 | 关键文件 |
|:---|:---|:---|
| `src/main.zig` | 命令行主入口，子命令场景分发、报表落盘、退出码 | `main.zig` |
| `src/cli.zig` | 统一参数解析、URL 解析、协议枚举、各场景 `--help` | `cli.zig::Config.parseArgs` |
| `src/signals.zig` | SIGINT/SIGTERM 原子置位；场景在 tick 点收尾出部分报表 | `signals.zig` |
| `src/config/` | 纯 Zig TOML 解析与配置校验（target/cluster/ladder/soak/sla/baseline） | `toml.zig`, `config.zig` |
| `src/engine/` | 零拷贝/事件驱动多协议引擎 | 见 §3 |
| `src/proto/` | 协议状态机与编解码 | `address.zig`, `hpack.zig`, `qpack*.zig`, `protobuf.zig`, `websocket_frame.zig`, `quic_client_tls.zig` |
| `src/scenarios/` | 全场景编排 + 统一执行抽象 | `runner.zig`, `ladder.zig`, `adaptive.zig`, `capacity.zig`, `chaos.zig`, `template.zig`, `transaction.zig` |
| `src/agent/` | 常驻轻量 Daemon Agent（默认监听 9091，RPC 控制面，多任务槽可配） | `agent.zig` |
| `src/orchestrator/` | 跨节点集群协同：节点发现、SSH 部署、分布式发流、T0 屏障 | `cluster.zig`, `remote_exec.zig`, `agent_cluster.zig` |
| `src/doctor/` | 环境与硬件诊断（NUMA、大页、NIC 队列、系统调优） | `doctor.zig` |
| `src/report/` | 多维报表引擎 | `html.zig`, `markdown.zig`, `prometheus.zig`, `csv.zig`, `timeseries.zig`, `grafana`(经由 report.zig) |
| `src/stats/` | 高精度时延/吞吐度量与采样 | `metrics.zig`(内含 `LatencyHistogram` 分段线性桶 + `HistogramSnapshot`), `ddsketch.zig`, `environ.zig`, `procsample.zig`, `saturation.zig`, `time.zig` |
| `src/security/` | 控制面安全护栏 | `guard.zig` |
| `src/webui/` | 嵌入式 Web 控制台与 CI/CD API（按层拆分） | 见 §4 |

> 想按**文件**逐个对照、或了解构建/测试与扩展点，见 [开发、构建与测试](18-development-testing.md)。

---

## 3. 引擎层（`src/engine/`）

引擎层是性能与协议正确性的核心。每个协议一个独立引擎，共享连接生命周期原语。

- **`conn_fsm.zig`** —— H1/H2/H3 三协议**共用**的连接生命周期原语：指数退避、非阻塞
  TCP 建链、TLS 客户端握手。用 `anytype`（comptime 特化）接收连接对象，**不引入虚表、
  不引入运行时间接调用**，生成的机器码与各协议原地内联同名逻辑等价；字段名即契约，
  缺字段直接编译失败。契约字段：`fd / state / id / host / bind_ip / target_addr /
  target_addr_len / ssl / ssl_ctx / hs_start_ns / hs_done / reconnect_attempts /
  next_retry_ns / last_activity_ns`。
  - **有意不抽的两处**：`maintain` 的 expecting 谓词（三协议状态机拓扑不同）；
    in-flight 记账（H1 是 FIFO 环，H2/H3 是流槽位数组扫描）。
- **`worker.zig`** —— 单 Worker 线程主体：持有 `epoll_fd`、各协议连接数组、
  `WorkerMetrics`，通过原子计数（`progress_completed/errors/bytes`）向控制线程发布进度。
- **`http1.zig` + `http1/`** —— HTTP/1.1 连接池与 Pipeline（`session.zig` 会话状态机、
  `response.zig` 响应解析）。
- **`http2.zig` + `http2/`** —— HTTP/2 多路复用（`frames.zig` 帧编解码、`hpack` 交互、
  `flow.zig` 流控、`slots.zig` 流槽位、`request.zig` 请求构造）。
- **`http3.zig` + `http3/`** —— HTTP/3 QUIC 原生引擎（`quic_setup.zig`、`callbacks.zig`、
  `parser.zig`、`slots.zig`），基于 zlquic/ngtcp2。
- **`websocket.zig`** —— RFC 6455 非阻塞 epoll 双向流引擎。
- **`grpc.zig`** —— gRPC：复用 HTTP/2 帧层 + 5 字节 Envelope 编码 + Protobuf。
- **`csys.zig`** —— C 系统调用/常量薄封装。

详见 [协议引擎](04-protocols.md)。

---

## 4. WebUI 层（`src/webui/`）—— 分层依赖契约

控制台按层拆分，**依赖只能自下而上**，同层不互相依赖：

```
static.zig   嵌入式暗黑玻璃拟态 SPA（最底层，纯资源；assets/ 为单一来源，@embedFile 编译期嵌入）
   ▲
futex.zig    跨线程 futex 互斥量（最底层原语，无向上依赖）
   ▲
job_store.zig  任务队列落盘（append-only 事件流 + 按 job_id 归并回放）
   ▲
http_util.zig  收分片 / 鉴权 / 响应封装 / 静态资源装载
   ▲
jobs.zig     任务状态机：内存面板 + 落盘恢复 + 请求体解析
   ▲
routes_jobs.zig  Job 列表/详情/证据/导出（REST 读侧）
   ▲
routes.zig   HTTP 路由与端点（集群、状态、WS、提交、阻塞式压测）
   ▲
routes_dispatch.zig  连接读取、鉴权、路径分发
   ▲
webui.zig    façade：只持有 startServer（监听 / accept / 线程派发）
```

- **`webui.zig`** 是对外唯一入口（façade），只负责 `startServer`：监听、accept、
  按连接派发线程。路由、任务、鉴权全部下沉。
- **`routes_dispatch.zig`** 负责读取请求/鉴权/路径分发；**`routes_jobs.zig`** 承接 Job
  列表、详情、证据与导出，`routes.zig` 保留集群/状态/WS/提交等端点。
- **`job_store.zig`** 解决"历史只活在内存"的问题：ui 重启/崩溃自愈后，`/api/v1/jobs`
  的历史从落盘 JSONL 回放恢复；非终态（QUEUED/RUNNING）在恢复时落成为 FAILED
  （进程已没了，那条任务事实上就是没跑完）。写失败只 WARN，绝不中断压测。
  落盘文件超过 1 MiB 触发压缩，只保留最近 512 行（`KEEP_LINES`）。
- **`futex.zig`** 提供**基于 Linux futex 的 `FutexMutex`**（3 状态协议：
  0=unlocked / 1=locked fast / 2=contended），快速路径 `cmpxchg` 无争用直接拿锁，
  慢路径短自旋 32 次 + `futex(WAIT)` 睡眠。锁竞争时线程睡眠而非自旋，高并发 API 请求下
  避免 CPU 空转；临界区短时仍走快速路径无系统调用开销。替换了早期 `SpinLock` 的
  CPU 空转问题。
- 并发上限可用 `ZLBENCH_MAX_CONCURRENT` 覆盖（默认 64）。

---

## 5. 执行流程（单次 run 场景）

```
main.zig
  └─ cli.Config.parseArgs()          解析参数 / URL / 协议
      └─ scenarios/runner.zig         按协议路由：
          ├─ 探测 CPU 核数 → 起 N 个 Worker 线程（engine/worker.zig）
          ├─ 每 Worker 独立 epoll，运行对应引擎主循环
          ├─ 控制线程周期采样：procsample(/proc) + 区间直方图快照 → timeseries
          ├─ signals 置位或到期 → 各 Worker 在 tick 点收尾
          └─ 聚合 WorkerMetrics → 应用 SLA/基线判定
              └─ report.exportRunReportsFull()  按需落 HTML/Prom/MD/CSV/JUnit
```

分布式（`-D`）时，`orchestrator/cluster.zig` 接管：向各 Agent 节点 `task/dispatch`
下发带 T0 纳秒时间戳的任务，轮询 `task/status` 收集，做加权合并聚合。详见
[分布式与集群](06-distributed-cluster.md)。

---

## 6. 构建管线（`build.zig`）

构建脚本的关键设计：

1. **依赖配置期探测**：`probeOpenSsl` / `probeNgtcp2Library` / `probeNgtcp2Headers`
   在配置期就检查库与头文件，缺失时打印"人话 + 三种修法"，而不是甩一句链接器天书。
2. **ngtcp2 三种链接方式**：
   - `-Dngtcp2-prefix=<prefix>`（默认 `/usr/local`，静态优先）
   - `-Dngtcp2-lib=<path>` 显式指定 `.a`/`.so`
   - `-Dstatic-ngtcp2=false` 改用系统库搜索（`libngtcp2-dev`）
   - 头文件路径：`<prefix>/include` → `/usr/include` → `/usr/local/include` →
     `../zlquic/src/engine/ngtcp2`。
3. **可复现版本注入**：`detectGitSha()` 从 `.git/HEAD`、ref、`packed-refs` 逐级读出
   当前提交 sha（读不到写 `unknown`，绝不回退到时间戳伪值）；`-Dgit-sha=` 可显式覆盖，
   `-Dversion=` 覆盖显示版本。二者进入 `build_options` 模块，供 `stats/environ.zig` 写进报告。
4. **依赖模块**：zlcore 以 `backend=.posix` 接入；zlquic 以 `engine="hybrid"` 接入。
5. **测试入口**：`zig build test` 编译 `src/main.zig` 为 test artifact 并运行内联
   `test` 块（单元 + 集成混编）。

构建产物：`zig-out/bin/zlbench`
作为快捷入口。

---

## 7. 设计原则总结

| 原则 | 落地方式 |
|:---|:---|
| 零外部运行时依赖 | 报表/UI/编解码全部纯 Zig 内嵌，静态链接 OpenSSL |
| 热路径零分配、无锁 | comptime `anytype` 原语、per-worker epoll、原子计数发布进度 |
| 契约前置、fail-closed | 字段名即编译期契约；参数错误/依赖缺失在最早处显式失败并给修法 |
| 分层依赖单向 | WebUI façade→routes→jobs→store→util→primitives，禁止反向 |
| 结论可判定 | run_id/环境元数据、区间分位、饱和检测、CI + 重复采样，见 [度量](07-metrics-measurement.md) |
| 诚实标注边界 | 实验性能力（H3、transaction）与近似口径（分布式聚合）在代码与文档双重明示 |
| JSON 输出统一到 stdout | `--json` 机器可读输出走 `metrics.printStdout`（`std.c.write(1,...)`），非 `std.debug.print`（stderr）；人类可读表格/错误仍用 stderr（正确行为） |
| 多协议多线程 | H1/H2/H3 走 `engine/worker.zig` per-协议连接数组 + epoll；WS/gRPC 走 `WsGrpcThreadCtx` 多线程池（每线程独立 epoll + 连接子集） |
