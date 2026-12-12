# 08 · 报表与监控

报表由 `src/report/` 生成，纯 Zig 实现，不依赖网络与 CDN。同一份度量结果可导出为多种格式：
HTML 与终端给人看，JSON/Prometheus/CSV 给机器读，Markdown/JUnit 接 CI，Grafana Dashboard 接大盘。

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

## 2. HTML 报表（`html.zig`）

单文件 HTML，零外部 CDN：内嵌交互式 SVG 延迟 CDF 曲线，同时绘制吞吐与区间 P99 折线
（依赖时序数据）。`escHtml` 对 `title` / `target_url` 等用户可控输入做 HTML 实体转义，
避免注入与 XSS。文件自包含，可直接作为 CI artifact 下载查看。

## 3. Prometheus / OpenMetrics（`prometheus.zig`）

`--prom` 输出符合 OpenMetrics 的指标，包含直方图桶：

```
zlbench_latency_ms_bucket{le="..."}   # 累积桶
zlbench_latency_ms_sum
zlbench_latency_ms_count
```

只有分位数标量时，Prometheus 侧无法跨实例聚合，也无法用 `histogram_quantile()` 复核；
累积桶能做这两件事。run 与 ladder 各有对应的写出函数。`/metrics` 端点（WebUI）也可直接被
Prometheus 抓取，见 [CI/CD 门禁集成](10-cicd-integration.md)。

## 4. Markdown（`markdown.zig`）

摘要表格（run / ladder 两型），用于贴进 PR 评论。

## 5. CSV 与 JUnit XML（`csv.zig`）

`target_url` / `host` / `cpu_model` 等自由文本可能含逗号、引号、`&`、`<`，两种格式都要转义：

- CSV 按 RFC4180 用引号包裹（`csvCell`），否则错列。
- JUnit XML 转义 XML 实体（`xmlEsc`）。裸 `&` 在 query string 里很常见，不转义会让
  Jenkins/GitLab 解析失败。
- `scripts/test_exporters.sh` 做解析回环门禁：导出的 `--csv/--junit/--prom` 用真实解析器
  再解析一遍，抓自由文本未转义导致的下游解析失败。

## 6. 区间时序（`timeseries.zig`）

每秒一行 `qps / requests / errors / bytes / p50 / p99 / rss_kb / fds / cpu_pct`
（`.csv` / `.jsonl`），供外部画图或与监控对账。区间分位口径见
[度量与测量](07-metrics-measurement.md) §3。

## 7. Grafana Dashboard（`writeGrafanaDashboard`）

`report --grafana-dashboard > dashboard.json` 生成 Dashboard JSON 模板，配合 Prometheus
数据源即可展示。`report.zig` 内有测试校验其 JSON 语法合法。

## 8. 终端输出（`report.zig` / `stats/metrics.zig`）

`metrics.printStdout` 输出 ANSI 彩色实时吞吐与汇总；`--latency` 打印详细分位延迟表。
`--json` 输出完整机器可读聚合，含分布式 `nodes` 数组、`valid` / `validity_reason`、
`latency_buckets` 稀疏桶串、`latency_co_ms` 连接级分位、`client_saturation` 客户端饱和摘要。

| 输出类型 | 通道 | 函数 | 说明 |
|:---|:---|:---|:---|
| `--json` 机器可读 JSON | stdout (fd=1) | `metrics.writeStdout` / `printStdout` | CI 重定向时不会丢 |
| 人类可读表格/延迟表 | stderr (fd=2) | `std.debug.print` | 非 JSON 模式的默认输出 |
| 错误/告警消息 | stderr (fd=2) | `std.debug.print` | 不干扰 JSON 解析 |

> `--json` 模式下人类可读日志仍写 stderr。因此 `zlbench run --json ... 2>/dev/null`
> 只取 JSON，`zlbench run ... 2>&1` 同时看到 JSON 与日志。

## 9. 导出示例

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
