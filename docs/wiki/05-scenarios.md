# 05 · 场景编排

`src/scenarios/` 提供 8 种压测场景，全部经统一执行抽象 `runner.zig` 驱动底层协议引擎。
本文描述每种场景的目标、算法、关键参数与判定口径。

---

## 0. 统一执行抽象 `runner.zig`

所有场景共用的路由与线程管理：

- 按协议路由到 H1/H2/H3（`engine/worker.zig`）或 WS/gRPC（`WsGrpcThreadCtx` 多线程池）。
- **H1/H2/H3 路径**：`threads` 个 Worker 线程，每线程独立 epoll + 连接子集；
  连接按 `connections / threads` 向上取整分配（余数分给前几个 Worker）；
  控制线程周期采样：`procsample`(/proc) + 区间直方图快照 → `report/timeseries`；
  支持可选 `SampleHook` 回调（soak 用它做区间取样而不重建引擎）。
- **WS/gRPC 路径**：`runWsGrpcMultiThreaded` 启动 `threads` 个 `WsGrpcThreadCtx` 线程，
  每线程独立 `runWebSocketEngine`/`runGrpcEngine` 实例（独立 epoll + 连接子集），
  控制线程 50ms 轮询粒度检查超时与信号，结束时 `stop_flag.store(true)` 通知所有线程收尾，
  最后聚合各线程 `WorkerMetrics`。注意：WS/gRPC 路径不支持 `SampleHook` 区间回调
  （退化为单样本，soak 场景会补一个覆盖整轮的样本）。
- 与 `signals.zig` 协作：SIGINT/SIGTERM 在 tick 点收尾，落**部分报表**而非丢弃。
  中止时窗口截短到实际结束时刻（`measured_end`），否则 QPS 分母仍是标称时长（虚假低吞吐）。
- 输出聚合 `WorkerMetrics` 供 SLA/基线判定。

---

## 1. `run` —— 极速基准

标准单次压测，实时吞吐指标。支持全部协议、Pipeline、streams、限速、TLS、双栈。
可选 `--timeseries`、`--json`、`--html/--prom/--md/--csv/--junit` 导出。
详见 [快速上手](02-quickstart.md)。

---

## 2. `ladder` —— 阶梯扫描 + SLA 门禁

自动化并发梯度（`-g 5000,10000,20000`）逐档打满，每档测 QPS/分位并应用 SLA 门禁。

**统计严谨性**（核心设计）：
- 每档默认 `repeat=3`，输出 `mean ± 95%CI`；小样本用 t 分布
  （n=2→12.706，n=3→4.303，…）。
- 相邻档判定：`improvement` / `plateau` / `regression` / `undetermined`。
  判定顺序：CI 分离 → 看方向；否则相对增益 ≥5% → improvement，≤-5% → regression，
  其余 → plateau。
- **CI 半宽 > 25% 均值时一律 `undetermined` / `inconclusive`**（n=2 时 78% 的增长也判不了，
  绝不硬报拐点）——噪声平台不谎报提升。
- `stop_on_fail`（默认 true）：SLA 失败即停更高档位，fail-fast 保护被测系统；
  `--keep-going` 可关闭。

详见 [度量与测量严谨性](07-metrics-measurement.md)。

---

## 3. `soak` —— 长期稳定性浸泡

长期稳态并发 + 周期采样（`--interval`），关注 RSS 漂移、连接泄漏、缓慢劣化。

- `duration_s` 总时长、`interval_s` 采样周期、`concurrency` 并发、`cooldown_s` 阶段冷却。
- `max_rss_growth_pct`：RSS 增长门禁阈值（0 = 只报告不门禁）。
- 依赖 `stats/procsample.zig` 采 `/proc` 的 RSS/fd/CPU tick。

---

## 4. `baseline` —— 基线捕获与回归对比

```
zlbench baseline capture ...   捕获历史基线（写 baseline.json）
zlbench baseline check   ...   与基线对比，超阈值判回归
```

阈值来自 `[baseline]` 段：`qps_regression_pct`（QPS 衰退 %）、`p99_regression_pct`
（P99 恶化 %）、`max_error_rate_pct`。回归超阈值即 fail-closed 退出码 2。

---

## 5. `adaptive` —— 闭环拐点探测与安全熔断

自主闭环加压，逼近容量 **Knee-Point**（拐点）与 70% 安全容量。

- **AIMD 加压**：起步 `--init-concurrency`（默认 100），逐 `--step-duration`（默认 2s）
  探测上探；退化时按 `--backoff`（默认 0.75）乘性回退。
- **熔断条件**：`circuit_broken` 由 P99 超 `--sla-p99`（默认 50ms）或错误率超
  `circuit_breaker_error_rate` 触发，SLA 悬崖毫秒级熔断，杜绝打崩生产集群。
- 收敛输出 `knee_point_qps` / `knee_point_concurrency` / `knee_point_p99_ms`。
- **样本有效性优先**：不通过档的 QPS/分位不可信，禁止参与峰值与拐点判定；
  因 `max_steps` 上限提前收敛时标注"结果区间可能未覆盖真实拐点"。

---

## 6. `capacity` —— C10k~C100k+ 连接容量分级

面向"连接数天花板"而非吞吐的分级验证。三种场景（`-s/--scenario A|B|C`）：

| 场景 | 名称 | 行为 |
|:---|:---|:---|
| **A** | Idle Connections | 大量空闲连接，测纯连接维持能力（established/dropped/connect_failures/reconnects） |
| **B** | Keep-Alive Heartbeat | 稳态连接 + 周期心跳（`heartbeats_sent/success/failed`），测保活生命周期 |
| **C** | Full Saturation Churn | 满容量高频建拆翻涌，测连接吞吐极限 |

关键指标：`target_conns`、`established_conns`、`dropped_conns`、`connect_failures`、
`connect_pending_timeout`、`connect_errno`、`reconnects`、`connect_rate`。
统一 `sockaddr_storage` + 真实 `socklen_t`，支持 IPv6。

---

## 7. `chaos` —— 混沌注入

在已建立的连接上注入异常，验证被测系统的容错与恢复。`--type` 选模式：

| 模式 | 语义 |
|:---|:---|
| `kill` | Kill-9 暴毙： abrupt TCP RST 关闭（不发 FIN） |
| `stall` | 空闲突发：连接长时间不发数据 |
| `flood` | 瞬时大量连接洪水冲击 |
| `partial` | 部分连接随机终止（示例：终止 30%） |
| `slowloris` | 慢速发送保持连接占用，耗尽服务端连接槽 |

记录 `injected_events`、`partial_killed`、`burst_p99_ms` 等。`--seed` 可复现随机注入。

---

## 8. `transaction` —— 会话级事务链【原型 / EXPERIMENTAL】

设计目标：多步上下文串联（登录 → 取 token → 带 token 请求）。

- **`template.zig`** —— 动态占位符模板渲染引擎：`{{uuid()}}`（RFC 4122 v4）、
  `{{timestamp_ms()}}`、`{{counter()}}`（原子递增）、`{{var.<key>}}`（上下文提取变量）。
- **`transaction.zig`** —— `TransactionStep` 步骤解析 + JSON 字段提取（上下文变量回填）已就绪。
  模板语法、容量限制与 fail-closed 错误详见 [动态请求模板](17-request-templating.md)。

**现状（务必知悉）**：**多步串联尚未接入执行引擎**。`zlbench transaction` 当前等价于
单请求 `run`；传入 `{"steps": ...}` 会被 **fail-closed 拒绝（退出码 2）**，绝不会把单请求
指标冒充事务链指标。详见 [已知限制](12-known-limitations.md)。

---

## 9. `doctor` —— 环境与硬件诊断（辅助场景）

虽归在 `src/doctor/`，常与场景配合：检查 NUMA 亲和、大页、NIC 队列/RSS、系统调优
（fd 上限、somaxconn、tcp 参数等），给出修复建议。`-D` 可对全集群节点执行。
详见 [分布式与集群](06-distributed-cluster.md)。
