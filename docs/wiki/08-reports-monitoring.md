# 08 · 报表与监控生态

zlbench 内建多维报表引擎（`src/report/`），全部**纯 Zig 生成、零网络/零 CDN 依赖**。
同一份度量结果可一键导出多种模态，覆盖人看（HTML/终端）、机器读（JSON/Prometheus/CSV）、
CI 集成（Markdown/JUnit）、大盘（Grafana）。

---

## 1. 导出器一览

| 模态 | 文件 | 入口函数 | CLI |
|:---|:---|:---|:---|
| **HTML** | `html.zig` | `writeRunHtml` / `writeLadderHtml` | `--html <f>` / `report --html` |
| **Prometheus / OpenMetrics** | `prometheus.zig` | `writeRunPrometheus` / `writeLadderPrometheus` / `writeGrafanaDashboard` | `--prom` / `--export-prometheus` |
| **Markdown** | `markdown.zig` | `writeRunMarkdown` / `writeLadderMarkdown` | `--md` / `--markdown` |
| **CSV** | `csv.zig` | `writeRunCsv` | `--csv` |
| **JUnit XML** | `csv.zig` | `writeRunJunitXml` | `--junit` |
| **区间时序** | `timeseries.zig` | (CSV/JSONL 每秒行) | `--timeseries <f.csv\|f.jsonl>` |
| **Grafana Dashboard** | `prometheus.zig` | `writeGrafanaDashboard` | `report --grafana-dashboard` |
| **终端 ANSI** | `report.zig` | 彩色实时/汇总输出 | 默认 stdout |
| **JSON** | `metrics.zig` 等 | `--json` 机器可读聚合 | `--json` |

编排入口在 `report.zig`：`exportRunReportsFull(html,prom,md,csv,junit,meta,agg)`、
`exportLadderReports`、`exportAdaptiveReports`、`exportGrafanaDashboard`。

---

## 2. HTML 报表（`html.zig`）

**暗黑玻璃拟态**交互式报告，零外部 CDN：

- 内嵌原生**交互式 SVG 延迟 CDF 曲线**；同时绘制吞吐与区间 P99 折线（依赖时序数据）。
- `escHtml` 对用户可控输入（`title` / `target_url` 等）做 HTML 实体转义，**防注入/XSS**。
- 单文件自包含，可直接作为 CI artifact 下载查看。

---

## 3. Prometheus / OpenMetrics（`prometheus.zig`）

`--prom` 输出符合 OpenMetrics 的指标，关键是**直方图桶**：

```
zlbench_latency_ms_bucket{le="..."}   # 累积桶
zlbench_latency_ms_sum
zlbench_latency_ms_count
```

只有分位数标量时无法在 Prometheus 侧跨实例聚合、也无法用 `histogram_quantile()` 复核；
导出累积桶解决了这两点。run 与 ladder 各有对应写出函数。

`/metrics` 端点（WebUI）也可直接被 Prometheus 抓取，见 [CI/CD 门禁集成](10-cicd-integration.md)。

---

## 4. Markdown（`markdown.zig`）

面向 **CI/CD PR 评审**的摘要表格（run / ladder 两型），贴进 PR comment 即读。

---

## 5. CSV 与 JUnit XML（`csv.zig`）【转义严谨性】

CI 管道友好格式。正确性要点：`target_url` / `host` / `cpu_model` 等**自由文本**可能含
逗号、引号、`&`、`<`：

- **CSV** 必须按 RFC4180 引号包裹（`csvCell`），否则错列。
- **JUnit XML** 必须转义 XML 实体（`xmlEsc`）——裸 `&` 极常见于 query string，不转义会
  直接让 Jenkins/GitLab 解析失败。
- 由 `scripts/test_exporters.sh` 做**解析回环门禁**：导出的 `--csv/--junit/--prom` 经真实
  解析器再解析，抓"自由文本未转义导致的下游解析失败"。

---

## 6. 区间时序（`timeseries.zig`）

每秒一行 `qps / requests / errors / bytes / p50 / p99 / rss_kb / fds / cpu_pct`
（`.csv` / `.jsonl`）。供外部画图或与监控对账。区间分位口径见
[度量与测量严谨性](07-metrics-measurement.md) §3。

---

## 7. Grafana Dashboard（`writeGrafanaDashboard`）

`report --grafana-dashboard > dashboard.json` 生成预配置 Dashboard JSON 模板，
配合 Prometheus 数据源即可开箱展示。`report.zig` 内有测试校验其 JSON 语法合法性。

---

## 8. 终端输出（`report.zig` / `stats/metrics.zig`）

`metrics.printStdout` 提供 ANSI 彩色实时吞吐与汇总；`--latency` 打印详细分位延迟表。
`--json` 输出完整机器可读聚合（含分布式 `nodes` 数组、`valid` / `validity_reason`、
`latency_buckets` 稀疏桶串、`latency_co_ms` 连接级分位、`client_saturation` 客户端饱和摘要）。

**输出通道规范**：

| 输出类型 | 通道 | 函数 | 说明 |
|:---|:---|:---|:---|
| `--json` 机器可读 JSON | **stdout** (fd=1) | `metrics.writeStdout` / `printStdout` | CI/CD 重定向时不丢 |
| 人类可读表格/延迟表 | stderr (fd=2) | `std.debug.print` | 非 JSON 模式的默认输出 |
| 错误/告警消息 | stderr (fd=2) | `std.debug.print` | 不干扰 JSON 解析 |

> `--json` 模式下所有人类可读日志仍输出到 stderr。因此 `zlbench run --json ... 2>/dev/null`
> 可以干净地只取 JSON，而 `zlbench run ... 2>&1` 可以同时看到 JSON 与日志。

---

## 9. 一键生成示例

```bash
# 压测时直接落多种报表
./zig-out/bin/zlbench run -c 1000 -d 30s \
  --html report.html --prom metrics.prom --md summary.md \
  --csv result.csv --junit result.xml \
  --timeseries run.csv \
  http://127.0.0.1:8080/

# 事后从 result.json 再生成
./zig-out/bin/zlbench report result.json --html report.html
./zig-out/bin/zlbench report result.json --prom metrics.prom
./zig-out/bin/zlbench report --grafana-dashboard > dashboard.json
```
