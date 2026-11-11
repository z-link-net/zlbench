# 07 · 度量与测量严谨性

压测结论只有在"**环境可复现、噪声可量化、天花板可识别**"时才成立。zlbench 把这三件事
写进产物（JSON/HTML/Prometheus），而不是只写进文档。核心实现集中在 `src/stats/`。

---

## 1. 延迟直方图 `LatencyHistogram`（`stats/metrics.zig`）

分段线性桶直方图（`BUCKET_COUNT = 1536`），兼顾低延迟精度与高延迟覆盖：

| 区间 | 桶宽 | 桶数 |
|:---|:---|:---|
| `< 100us` | — | 1 |
| `100us ~ 10ms` | 100us | 100 |
| `10ms ~ 1s` | 1ms | 990（消除 ±5ms 阶梯误差） |
| `1s ~ 30s` | 150ms | 200 |
| `>= 30s` | — | 1 |

- 每次 `record` 累加 `count / sum_ns(u128) / min_ns / max_ns`。
- **`percentile(p)`** 用**相邻桶线性插值**平滑，消除阶梯误差（P3-12）。
- **`merge`** 只加非零桶（P0-3）：典型压测延迟集中在少数桶，全量遍历在多节点聚合时开销显著。

---

## 2. DDSketch（`stats/ddsketch.zig`）

相对误差可控的分布式分位数摘要（基于 Datadog DDSketch 论文 KMSVS 2019）：

- 核心：`idx = ceil(log_gamma(value/offset))`，`gamma = (1+α)/(1-α)`，α 为目标相对误差。
- 每桶只存计数，**合并即桶对桶相加，零信息丢失**，百分位误差受 α 约束（典型 α=1% 约 900 桶）。
- 约束：仅非负值（延迟恒正满足）；零/负丢弃；超 max_value 计入末桶（保守）。
- 用于多节点汇总时保证百分位误差可控，优于"只报 p50/p90/p99/max 四段"。

---

## 3. 区间分位 vs 累积分位（`HistogramSnapshot`）

**累积分位会把前 10 秒的坏数据永久稀释进后面每一行**，失去"何时开始劣化"的信息。
zlbench 输出**区间分位**：

- 逐 worker 发布 `HistogramSnapshot`（**3 槽轮转 + `seq` 原子校验**）：读者做一次整块拷贝
  （~12KB memcpy，微秒级），用 `seq` 前后比对识别发布滞后。
- `intervalFrom(cur, prev)`：**相邻两次累积快照逐桶 `-|` 饱和相减**得区间分布，无需清空
  数据面直方图；读者读到更旧的槽时相减饱和到 0，绝不出现负桶。
- 首个区间以空基线计算。

---

## 4. 区间时序导出 `--timeseries`（`report/timeseries.zig`）

每秒一行：`qps / requests / errors / bytes / p50 / p99 / rss_kb / fds / cpu_pct`
（`.csv` 或 `.jsonl`）。只有一个总平均值会掩盖抖动（前半段 60k、后半段 20k 的平均值看起来
还行）；HTML 报表同时绘制吞吐与区间 P99 折线。

> 分布式模式各节点只做本地区间采样，`--timeseries` 在分布式下**自动跳过并告警**（宁缺毋滥）。

---

## 5. /proc 采样（`stats/procsample.zig`）

控制线程周期采 `/proc`：
- 进程侧：RSS、fd 数、CPU tick。
- 内核侧：`softnet` drop、TCP `RetransSegs`（累计计数器，只有首末差值有意义）。

---

## 6. 客户端饱和检测（`stats/saturation.zig`）

**先撞墙的往往是发压机自己**。发压机饱和时测得的是"压机天花板"，必须推翻样例有效性，
而不是给个漂亮数字。判据（critical）：

| 维度 | 阈值 | validity_reason token |
|:---|:---|:---|
| CPU | 连续 2 个区间 ≥ 98% × 核数（`cpu_ratio_crit=0.98`，过滤启动抖动需连续区间） | `client_cpu_saturated` |
| softnet drop | ≥ 1000/s（`drop_rate_crit`） | `client_softnet_drops` |
| TCP 重传 | ≥ 0.5%（`retrans_pct_crit`） | （重传类 token） |
| fd | ≥ 95% rlimit（`fd_ratio_crit=0.95`） | （fd 类 token） |

任一 critical → `valid=false` + `validity_reason=client_*_saturated`（机器可读稳定 token）。
`--json` 与门禁据此判定：无效样本不参与 SLA/拐点结论，退出码 2。

---

## 测量截止后的排空

H1/H2/H3 在测量截止时停止新请求，最多再处理 `min(--timeout, 5s)` 的已发请求。
`duration_s`、QPS、吞吐、响应状态和延迟只统计测量窗口；`drain_duration_s`、
`requests_drained_completed`、`requests_drained_failed` 单独报告排空结果。
守恒式为 `requests_sent = requests_completed + requests_failed + requests_drained_completed +
requests_drained_failed + requests_aborted_at_stop`。排空上限后仍未终结的请求计入
`requests_aborted_at_stop`，结果标为 `drain_incomplete`。

WebSocket/gRPC 使用独立运行器，不适用上述 HTTP 排空计数。

## 7. 重复与置信区间（ladder）

单次测量无法区分"真的提升 3%"和"跑动噪声"。`ladder` 默认 `repeat=3`：

- 小样本用 **t 分布**算 `mean ± 95%CI`（n=2→12.706，n=3→4.303，…）。
- 相邻档判定顺序：**CI 分离 → 看方向**；否则相对增益 ≥5% → `improvement`，
  ≤-5% → `regression`，其余 → `plateau`。
- **CI 半宽 > 25% 均值时一律 `undetermined` / `inconclusive`**——n=2 时哪怕 78% 的增长
  也判不了，绝不硬报拐点。

---

## 8. run_id 与环境元数据（`stats/environ.zig`）

一份性能报告若缺 run_id / git sha / CPU / 内核 / sysctl / 节点列表，就无法复现。
`RunEnvironment` 采集一次运行的可复现快照：

| 字段 | 来源 |
|:---|:---|
| `run_id` | 让日志、报告、soak 采样、Prometheus 序列对齐 |
| `git_sha` | build 期注入（`build.zig::detectGitSha`，支持 `-Dgit-sha=`；读不到写 `unknown`） |
| SUT 版本 | `ZLBENCH_SUT_SHA` 注入，跨仓库联动排查用 |
| `kernel` / `cpu_model` | `/proc/sys/kernel/*`、`/proc/cpuinfo`（ARM 退化 Hardware/Processor） |
| 关键 sysctl | `/proc/sys/*`（fd、somaxconn、tcp 参数等） |
| CPU 核数、随机种子 | `std.Thread.getCpuCount`、`--seed` |

"升级后 P99 变差"能直接定位到具体提交与机器差异，而不是靠回忆。

---

## 9. Prometheus 直方图（`report/prometheus.zig`）

`report --prom` 输出 `zlbench_latency_ms_bucket{le=...}` / `_sum` / `_count`（累积桶）。
只有分位数标量时无法在 Prometheus 侧跨实例聚合，也无法用 `histogram_quantile()` 复核；
直方图桶解决了这两点。详见 [报表与监控生态](08-reports-monitoring.md)。

---

## 10. 时间原语（`stats/time.zig`）

`nanoTimestamp()`（单调，测延迟）、`wallNs()`（墙上时钟，T0 屏障对齐）、`sleepNs()`（有界等待）。

---

## 11. JSON 输出统一到 stdout（`metrics.printStdout`）

**所有 `--json` 机器可读输出必须走 `metrics.writeStdout` / `printStdout`（`std.c.write(1,...)`），
而非 `std.debug.print`（后者写 stderr）。** 否则 CI/CD 管道用 `2>/dev/null` 或 `>` 重定向时
JSON 会丢失。

- `writeStdout(bytes)`：循环 `std.c.write(1, ...)` 直到全部写完，处理短写。
- `printStdout(fmt, args)`：`bufPrint` 格式化后调用 `writeStdout`，适合已知上限的小 JSON 片段。
- `AggregatedMetrics.printJson()` / `printJsonWithEnv()`：分段 `bufPrint` 写入 64KB 缓冲，
  任一段溢出则 **fail-closed 不输出 JSON**（让门禁看到空输出而失败，而非吐半截非法 JSON）。
- ladder/soak/chaos/capacity/doctor 等场景的 JSON 输出均已统一切换到 `printStdout`。
- **人类可读的彩色表格/错误消息仍用 `std.debug.print` 输出到 stderr**——这是正确行为，
  因为 JSON 模式与非 JSON 模式的输出通道应分离。

> 早期版本部分场景用 `std.debug.print` 输出 JSON 到 stderr，导致 CI 用 `2>/dev/null` 
> 过滤日志时 JSON 一起丢。统一到 stdout 后，`zlbench run --json ... 2>/dev/null` 
> 只过滤人类可读日志而保留 JSON。

---

## 口径边界小结

| 能力 | 单机 | 分布式 |
|:---|:---|:---|
| 区间时序 `--timeseries` | ✅ | ❌ 跳过并告警 |
| 客户端饱和检测 | ✅ | ❌ 各节点仅本地 valid，聚合取 AND |
| 分位聚合 | 精确重算 | **加权近似**（合并直方图桶），见 [已知限制](12-known-limitations.md) |
