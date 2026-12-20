# 07 · 度量与测量

压测结论依赖三个前提：环境可复现、噪声可量化、饱和可识别。三者都写进产物
（JSON/HTML/Prometheus），不只写在文档里。实现集中在 `src/stats/`。

## 1. 延迟直方图 `LatencyHistogram`（`stats/metrics_types.zig`，经 `metrics.zig` 再导出）

分段线性桶，`BUCKET_COUNT = 1536`：低延迟段桶窄，高延迟段桶宽。

| 区间 | 桶宽 | 桶数 |
|:---|:---|:---|
| `< 100us` | — | 1 |
| `100us ~ 10ms` | 100us | 100 |
| `10ms ~ 1s` | 1ms | 990（消除 ±5ms 阶梯误差） |
| `1s ~ 30s` | 150ms | 200 |
| `>= 30s` | — | 1 |

- `record` 每次累加 `count / sum_ns(u128) / min_ns / max_ns`。
- `percentile(p)` 在相邻桶之间线性插值，减小阶梯误差（P3-12）。
- `merge` 只加非零桶（P0-3）：压测延迟集中在少数桶，全量遍历在多节点聚合时开销明显。

## 2. DDSketch（`stats/ddsketch.zig`）

相对误差有上界的分布式分位数摘要，取自 Datadog DDSketch 论文（KMSVS 2019）。

- 桶索引 `idx = ceil(log_gamma(value/offset))`，`gamma = (1+α)/(1-α)`，α 为目标相对误差。
- 每桶只存计数，合并即桶对桶相加，百分位误差受 α 约束（典型 α=1% 约 900 桶）。
  多节点汇总用它保证误差可控，比只报 p50/p90/p99/max 四段更稳。
- 约束：只接受非负值（延迟恒正，满足）；零/负值丢弃；超 max_value 计入末桶（偏保守）。

## 3. 区间分位与累积分位（`HistogramSnapshot`）

累积分位会把前 10 秒的坏数据摊进后面每一行，丢掉"何时开始劣化"。zlbench 输出区间分位：

- 逐 worker 发布 `HistogramSnapshot`（3 槽轮转 + `seq` 原子校验）。读者做一次整块拷贝
  （约 12KB memcpy），用 `seq` 前后比对判断发布是否滞后。
- `intervalFrom(cur, prev)`：相邻两次累积快照逐桶 `-|` 饱和相减得到区间分布，不需要清空
  数据面直方图；读到较旧的槽时差值饱和到 0，不会出现负桶。
- 首个区间以空基线计算。

## 4. 区间时序导出 `--timeseries`（`report/timeseries.zig`）

每秒一行：`qps / requests / errors / bytes / p50 / p99 / rss_kb / fds / cpu_pct`
（`.csv` 或 `.jsonl`）。只看总平均会掩盖抖动：前半段 60k、后半段 20k，平均值仍看得过去。
HTML 报表同时绘制吞吐与区间 P99。

> 分布式模式下各节点只做本地区间采样，`--timeseries` 自动跳过并告警。

## 5. /proc 采样（`stats/proc_sample.zig`）

控制线程周期采 `/proc`：

- 进程侧：RSS、fd 数、CPU tick。
- 内核侧：`softnet` drop、TCP `RetransSegs`。后者是累计计数器，只有首末差值有意义。

## 6. 客户端饱和检测（`stats/saturation.zig`）

先撞墙的可能是发压机。发压机饱和时，测到的是发压机上限，此时样本判无效，不进入结论。
判据（critical）：

| 维度 | 阈值 | validity_reason token |
|:---|:---|:---|
| CPU | 连续 2 个区间 ≥ 98% × 核数（`cpu_ratio_crit=0.98`，用连续区间过滤启动抖动） | `client_cpu_saturated` |
| softnet drop | ≥ 1000/s（`drop_rate_crit`） | `client_softnet_drops` |
| TCP 重传 | ≥ 0.5%（`retrans_pct_crit`） | （重传类 token） |
| fd | ≥ 95% rlimit（`fd_ratio_crit=0.95`） | （fd 类 token） |

任一 critical 命中即 `valid=false`、`validity_reason=client_*_saturated`（机器可读的稳定 token）。
`--json` 与门禁据此判定：无效样本不参与 SLA/拐点结论，退出码 2。

## 测量截止后的排空

H1/H2/H3 在测量截止时停止发新请求，最多再处理 `min(--timeout, 5s)` 的已发请求。
`duration_s`、QPS、吞吐、响应状态和延迟只统计测量窗口；`drain_duration_s`、
`requests_drained_completed`、`requests_drained_failed` 单独报告排空结果。守恒式为
`requests_sent = requests_completed + requests_failed + requests_drained_completed +
requests_drained_failed + requests_aborted_at_stop`。排空上限后仍未终结的请求计入
`requests_aborted_at_stop`，结果标为 `drain_incomplete`。WebSocket/gRPC 使用独立运行器，
不适用上述 HTTP 排空计数。

## 7. 重复与置信区间（ladder）

单次测量分不清"提升 3%"和跑动噪声。`ladder` 默认 `repeat=3`：

- 小样本用 t 分布算 `mean ± 95%CI`（n=2→12.706，n=3→4.303，…）。
- 相邻档判定顺序：先看 CI 是否分离，再看方向；CI 重叠时相对增益 ≥5% 判 `improvement`，
  ≤-5% 判 `regression`，其余判 `plateau`。
- CI 半宽超过均值 25% 时输出 `undetermined` / `inconclusive`。n=2 时即使增长 78% 也不下结论。

## 8. run_id 与环境元数据（`stats/environ.zig`）

报告缺 run_id、git sha、CPU、内核、sysctl、节点列表，就无法复现。`RunEnvironment`
采集一次运行的可复现快照：

| 字段 | 来源 |
|:---|:---|
| `run_id` | 让日志、报告、soak 采样、Prometheus 序列对齐 |
| `git_sha` | build 期注入（`build.zig::detectGitSha`，支持 `-Dgit-sha=`；读不到写 `unknown`） |
| SUT 版本 | `ZLBENCH_SUT_SHA` 注入，跨仓库联动排查用 |
| `kernel` / `cpu_model` | `/proc/sys/kernel/*`、`/proc/cpuinfo`（ARM 退化 Hardware/Processor） |
| 关键 sysctl | `/proc/sys/*`（fd、somaxconn、tcp 参数等） |
| CPU 核数、随机种子 | `std.Thread.getCpuCount`、`--seed` |

"升级后 P99 变差"能定位到具体提交与机器差异，不必凭记忆。

## 9. Prometheus 直方图（`report/prometheus.zig`）

`report --prom` 输出 `zlbench_latency_ms_bucket{le=...}` / `_sum` / `_count`（累积桶）。
只有分位数标量时，Prometheus 侧无法跨实例聚合，也无法用 `histogram_quantile()` 复核；
累积桶能做这两件事。详见 [报表与监控](08-reports-monitoring.md)。

## 10. 时间原语（`stats/time.zig`）

`nanoTimestamp()`（单调，测延迟）、`wallNs()`（墙上时钟，T0 屏障对齐）、`sleepNs()`（有界等待）。

## 11. JSON 输出统一到 stdout（`metrics.printStdout`）

`--json` 的机器可读输出必须走 `metrics.writeStdout` / `printStdout`（内部 `std.c.write(1,...)`），
不走 `std.debug.print`（后者写 stderr）。否则 CI 用 `2>/dev/null` 或 `>` 重定向时 JSON 会丢。

- `writeStdout(bytes)`：循环 `std.c.write(1, ...)` 直到全部写完，处理短写。
- `printStdout(fmt, args)`：`bufPrint` 格式化后调用 `writeStdout`，适合已知上限的小 JSON 片段。
- `AggregatedMetrics.printJson()` / `printJsonWithEnv()`：分段 `bufPrint` 写入 64KB 缓冲，
  任一段溢出即 fail-closed 不输出 JSON，让门禁看到空输出而失败，而不是吐半截非法 JSON。
- ladder/soak/chaos/capacity/doctor 等场景的 JSON 输出已统一切换到 `printStdout`。
- 人类可读的彩色表格与错误消息仍用 `std.debug.print` 输出到 stderr。两种模式的通道分开。

> 早期版本部分场景用 `std.debug.print` 把 JSON 输出到 stderr，CI 用 `2>/dev/null`
> 过滤日志时 JSON 一起丢。统一到 stdout 后，`zlbench run --json ... 2>/dev/null`
> 只过滤人类可读日志，保留 JSON。

## 口径边界

| 能力 | 单机 | 分布式 |
|:---|:---|:---|
| 区间时序 `--timeseries` | 输出 | 跳过并告警 |
| 客户端饱和检测 | 本地判定 | 各节点仅本地 `valid`，聚合取 AND |
| 分位聚合 | 精确重算 | 加权近似（合并直方图桶），见 [已知限制](12-known-limitations.md) |
