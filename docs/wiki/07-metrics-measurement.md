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
- 该模块由旧名 `procsample.zig` 重命名（2026-12-20，commit `6e03614`），基线管理拆分到 `webui/jobs_baseline.zig`。

## 5.1 服务端采样（`stats/server_sample*.zig`）

2026-12-27 起（commit `71c3fc9`）新增服务端（`zlstackd`）指标采集：

- `--server-mgmt-socket <path>`：经管理面 UDS 调 `show app-runtime-json` 获取每 App 的
  runtime 数据（静态解析 + 周期轮询），默认 127.0.0.1 下也可显式开启；
- `--server-stats-output <file>`：运行结束写最终服务端 app-runtime 采样 JSON；
- `--server-timeseries <file>`：周期性写服务端 app-runtime 采样 JSONL（`server_sample_recorder.zig`）；
- 采样解析失败不再静默忽略，而是标记失败状态（`a6de601` 修复）。

## 5.2 客户端/服务端时序配对（`report/server_pairing.zig`）

`zlbench report --timeseries <client.jsonl> --server-timeseries <server.jsonl> --pair-output <pairs.jsonl>`
（或运行场景时同时指定三者；commit `a6de601`）按 REALTIME
墙钟把客户端逐秒窗口（带 `window_start_ns`/`window_end_ns`）与服务端周期累计快照对齐，
对累计计数器线性插值得到窗口增量；窗口覆盖不足或计数回退时显式标记/丢弃（不伪造配对）。
分布式模式由 `orchestrator/dist_timeseries.zig` 汇总各节点时序并附节点标识。

## 5.3 产物索引（`report/artifact_index.zig`）

`--artifact-index <manifest.json>`（commit `71c3fc9`）输出 JSON manifest：
运行元数据（`run_id`/timestamp/version/git_sha/sut_sha/nodes/target_url/proto/duration/concurrency/workers）、
结果摘要（`valid`/`validity_reason`/指标）与关联产物路径（HTML/Prom/Markdown/CSV/JUnit/
client timeseries/server_stats/server_pairs 等，最多 8 项）。导入 JSON 报告时保留源有效性判定（`ea2fec1`）。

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

### 固定速率对比的额外证据门禁

`valid=true` 不代表发生器已经达到目标速率，更不代表不同 SUT 的响应等价。
`scripts/validate_efficiency_pair.py` 是独立离线门禁，不改变通用 CLI 的 validity 语义，
也不启动/停止服务或变更网卡。现有 `report/server_pairing.zig` 配对 App 管理计数，
不能替代下述进程/系统 CPU 采样。

在 SUT 上先启动只读采样（时长必须覆盖建连、完整测量和结束边界）：

```bash
python3 scripts/sample_sut_resources.py --pid "$SUT_PID" --interval-ms 50 \
  --duration-s 45 --output sut-resources.jsonl
```

多个目标进程重复 `--pid`。输出独占创建，缺 PID、PID 重用、计数/时钟回退时非零退出，
不补零；SIGINT/SIGTERM 返回 130/143，保留已写行仅供诊断。整机 CPU 单列记录，包含其他
工作负载，不能归属于 SUT；guest 不重复计算。iowait 下降也会拒绝该窗口。

两臂均保存 `curl` 或其他协议客户端取得的原始头与解码后的正文（探测协议、URL、Host、
配置、环境必须与负载相同，不跟随重定向）；配置文件、生成器 hash 与 zlbench JSON 同时归档。
配对 manifest 路径相对于 manifest 自身目录，例如：

```json
{
  "schema_version": 2,
  "generator_sha256": "<64位小写sha256>",
  "response_sha256": "<预先固定正文的64位小写sha256>",
  "min_rate_ratio": 0.99,
  "max_clock_error_ns": 1000000,
  "max_boundary_gap_ns": 100000000,
  "arms": [
    {
      "name": "kernel",
      "config": "kernel.toml",
      "config_sha256": "<kernel.toml的64位小写sha256>",
      "h3_enabled": false,
      "resource_samples": "kernel-resources.jsonl",
      "server_processes": "kernel/lifecycle-owned.json",
      "clients": [{
        "report": "kernel-client1.json",
        "request_url": "http://sut.example/__d71_fixture",
        "pipeline": 1,
        "response_headers": "kernel.headers",
        "response_body": "kernel.body"
      }]
    }
  ]
}
```

示例只展开一臂；真实输入必须填入 2 或 3 臂，以及每臂所有发生器的对应 client 记录。
`python3 scripts/validate_efficiency_pair.py pair.json` 成功返回 0，否则返回 1 和机器可读原因。
它检查固定负载形状、逐发生器实际发送/成功速率均达到目标至少 99%、无失败/重传/drop、
生成器 hash、存档配置 hash、H3 开关、响应状态/正文 hash/除 Date 外全部头部一致。
每个 probe 必须是单个最终 200 响应；H1/H2/H3 分开建立配对，不能跨协议混合。

`python3 scripts/summarize_three_arm.py RUN_DIRECTORY` 可重验已归档的三臂 runner 产物并向标准输出
写 JSON。报告按预定顺序保留每个轮次，逐发生器列出成功 QPS 和 p99，并报告每臂 CPU 上下界。
任一预定轮次缺失、无效或缺完成标记，命令返回 1，对应阶段汇总留空。runner 完整执行后还会写入
`summary.json`。表内最大 p99 取各发生器的 p99 最大值。容量阶段的吞吐适用于计划中指定的并发。
正式三臂运行默认 6 组、每组 30 秒。组数需为 6、9 或 12，以均衡每臂的出场位置。
新版 `run_three_arm.py` 使用 v2 manifest。`server_processes` 指向对应臂的生命周期记录，包含 PID、
启动 tick（`starttime`）和可执行文件路径。采样器通过 `--server-processes` 逐样本检查 PID 和启动 tick，
首条样本写入后 runner 才启动发生器。离线门禁也核对这些身份，并使用校正时钟后的客户端窗口计算 CPU 上下界。
历史 v1 目录仍可汇总。`formal_sampling_complete` 要求 v2 身份证据、效率和容量阶段全部通过，以及组数与时长达标。
速率分母用纳秒测量窗口，不能使用 JSON 内舍入到两位小数的 `duration_s`；至少两个客户端
采样点才接受零重传/drop 观测。pipeline 为 runner 必填声明，不用 streams 猜测 H1 在途深度。

采样必须包围每臂全部 client 窗口；发生器起止错位与资源采样缺口受显式预算限制。
CPU 仅按外包围/内包含快照输出累计 ticks 上下界（附 tick 量化余量），不线性插值为精确值。
两机时钟误差预算必须有实际同步证据；工具能检查本地双时钟跳变，但不能自行证明跨机时钟偏差。
同样，配置的有效环境、probe 与负载的关联仍需 runner 归档核对，不因 manifest 写了声明就已证明。

这些是必要证据检查，不替代启动/恢复 runner、配对交替顺序、重复轮次与噪声分析，
也不收集 perf instructions/cycles；没有精确配对窗口的旧 perf 总数不得除以新窗口请求数。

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
