# 05 · 场景编排

`src/scenarios/` 下有 8 种场景，全部经统一执行抽象 `runner.zig` 驱动协议引擎。
下文按场景列出目标、算法、参数与判定口径。

## 0. 统一执行抽象 `runner.zig`

所有场景共用的路由与线程管理：

- 按协议路由到 H1/H2/H3（`engine/worker.zig`）或 WS/gRPC（`WsGrpcThreadCtx` 多线程池）。
- **H1/H2/H3 路径**：`threads` 个 Worker 线程，每线程独立 epoll 与连接子集；
  连接按 `connections / threads` 向上取整分配，余数分给前几个 Worker；
  控制线程周期采样 `proc_sample`(/proc) 与区间直方图快照，写入 `report/timeseries`；
  支持可选 `SampleHook` 回调（soak 用它做区间取样，不重建引擎）。
- **WS/gRPC 路径**：`runWsGrpcMultiThreaded` 启动 `threads` 个 `WsGrpcThreadCtx` 线程，
  每线程一个独立 `runWebSocketEngine`/`runGrpcEngine` 实例（独立 epoll 与连接子集）；
  控制线程按 50ms 轮询检查超时与信号，结束时 `stop_flag.store(true)` 通知所有线程收尾，
  最后聚合各线程 `WorkerMetrics`。该路径不支持 `SampleHook` 区间回调，退化为单样本，
  soak 场景会补一个覆盖整轮的样本。
- 与 `signals.zig` 协作：SIGINT/SIGTERM 在 tick 点收尾，落**部分报表**而非丢弃。
  中止时窗口截短到实际结束时刻（`measured_end`），否则 QPS 分母仍是标称时长，吞吐会偏低。
- 输出聚合后的 `WorkerMetrics`，供 SLA 与基线判定使用。

## 1. `run` —— 单次基准压测

单次压测，实时输出吞吐指标。支持全部协议、Pipeline、streams、限速、TLS、双栈。
可选 `--timeseries`、`--json`、`--html/--prom/--md/--csv/--junit` 导出。
详见 [快速上手](02-quickstart.md)。

## 2. `ladder` —— 阶梯扫描 + SLA 门禁

按 `-g 5000,10000,20000` 逐档加压，每档测 QPS 与分位并应用 SLA 门禁。

- 每档默认 `repeat=3`，输出 `mean ± 95%CI`；小样本用 t 分布（n=2→12.706，n=3→4.303，…）。
- 相邻档判定为 `improvement` / `plateau` / `regression` / `undetermined`：先看 CI 是否分离，
  再看方向；否则相对增益 ≥5% 判 improvement，≤-5% 判 regression，其余判 plateau。
- CI 半宽 > 25% 均值时一律 `undetermined` / `inconclusive`（n=2 时 78% 的增长也判不了，
  不硬报拐点）。
- `stop_on_fail`（默认 true）：SLA 失败即停更高档位，不再往上加压；`--keep-going` 关闭该行为。

详见 [度量与测量](07-metrics-measurement.md)。

## 3. `soak` —— 长期浸泡

长时间稳态并发，带周期采样（`--interval`），观察 RSS 漂移、连接泄漏与缓慢劣化。

- `duration_s` 总时长、`interval_s` 采样周期、`concurrency` 并发、`cooldown_s` 阶段冷却。
- `max_rss_growth_pct`：RSS 增长门禁阈值（0 表示只报告不门禁）。
- 采样由 `stats/proc_sample.zig` 读 `/proc` 的 RSS/fd/CPU tick。
- 服务端采样（2026-12-27 起）：`--server-mgmt-socket` / `--server-timeseries` 可周期采集 zlstack 管理面 `show app-runtime-json`；`--pair-output` 将客户端窗口与服务端累计快照配对，`--artifact-index` 写产物 manifest（见 [07 度量](07-metrics-measurement.md) §5.1-5.3）。

## 4. `baseline` —— 基线捕获与回归对比

```
zlbench baseline capture ...   捕获历史基线（写 baseline.json）
zlbench baseline check   ...   与基线对比，超阈值判回归
```

阈值取自 `[baseline]` 段：`qps_regression_pct`（QPS 衰退 %）、`p99_regression_pct`
（P99 恶化 %）、`max_error_rate_pct`。回归超阈值即 fail-closed 退出码 2。

## 5. `adaptive` —— 拐点探测与熔断

闭环加压，逼近拐点（Knee-Point）与 70% 安全容量。

- AIMD 加压：起步 `--init-concurrency`（默认 100），每 `--step-duration`（默认 2s）上探一档；
  退化时按 `--backoff`（默认 0.75）乘性回退。
- 熔断：P99 超 `--sla-p99`（默认 50ms）或错误率超 `circuit_breaker_error_rate` 时置
  `circuit_broken`，SLA 断崖时提前停止加压。
- 收敛输出 `knee_point_qps` / `knee_point_concurrency` / `knee_point_p99_ms`。
- 不通过档位的 QPS 与分位不可信，不参与峰值与拐点判定；因 `max_steps` 上限提前收敛时，
  输出标注「结果区间可能未覆盖真实拐点」。

## 6. `capacity` —— 连接容量分级

按连接数而非吞吐做分级验证。`-s/--scenario` 取 `A|B|C`：

| 场景 | 名称 | 行为 |
|:---|:---|:---|
| **A** | Idle Connections | 大量空闲连接，测连接维持能力（established/dropped/connect_failures/reconnects） |
| **B** | Keep-Alive Heartbeat | 稳态连接 + 周期心跳（`heartbeats_sent/success/failed`），测保活生命周期 |
| **C** | Full Saturation Churn | 满容量高频建拆翻涌，测连接吞吐 |

指标：`target_conns`、`established_conns`、`dropped_conns`、`connect_failures`、
`connect_pending_timeout`、`connect_errno`、`reconnects`、`connect_rate`。
地址统一用 `sockaddr_storage` 与真实 `socklen_t`，支持 IPv6。

## 7. `chaos` —— 异常注入

在已建立的连接上注入异常，观察被测系统的容错与恢复。`--type` 选模式：

| 模式 | 语义 |
|:---|:---|
| `kill` | 直接发 TCP RST 关闭（不发 FIN） |
| `stall` | 连接长时间不发数据 |
| `flood` | 瞬时大量连接冲击 |
| `partial` | 部分连接随机终止（示例：终止 30%） |
| `slowloris` | 慢速发送并保持连接，占用服务端连接槽 |

记录 `injected_events`、`partial_killed`、`burst_p99_ms` 等。`--seed` 可复现随机注入。

## 8. `transaction` —— 会话级事务链（原型）

目标是把多步上下文串起来（登录 → 取 token → 带 token 请求）。

- `template.zig`：动态占位符渲染，`{{uuid()}}`（RFC 4122 v4）、`{{timestamp_ms()}}`、
  `{{counter()}}`（原子递增）、`{{var.<key>}}`（上下文提取变量）。
- `transaction.zig`：`TransactionStep` 步骤解析与 JSON 字段提取（上下文变量回填）已就绪。

现状：多步串联尚未接入执行引擎。`zlbench transaction` 当前等价于单请求 `run`；
传入 `{"steps": ...}` 会被 fail-closed 拒绝（退出码 2），不会把单请求指标当成事务链指标。
模板语法、容量限制与 fail-closed 错误详见 [动态请求模板](17-request-templating.md)，
其他限制见 [已知限制](12-known-limitations.md)。

## 9. `doctor` —— 环境与硬件诊断（辅助场景）

代码在 `src/doctor/`，常与场景配合：检查 NUMA 亲和、大页、NIC 队列/RSS、系统调优
（fd 上限、somaxconn、tcp 参数等），并给出修复建议。`-D` 对全集群节点执行。
详见 [分布式与集群](06-distributed-cluster.md)。
