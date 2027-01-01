# 03 · CLI 参考

参数解析在 `src/cli.zig`（`Config.parseArgs`），场景分发在 `src/main.zig`。本页列出全部子命令、通用选项、URL/协议解析规则、配置字段与退出码；每个子命令都支持 `--help` / `-h` 打印专属帮助。

## 1. 子命令总览

| 子命令 | 别名 | 说明 |
|:---|:---|:---|
| `run` | （裸 URL 即等价 run） | 单次压测，实时吞吐指标 |
| `ladder` | | 并发阶梯扫描 + 每档 QPS/延迟 + SLA 门禁 |
| `soak` | | 长时间稳定并发 + 周期采样 |
| `baseline` | | 与历史基线对比 / 捕获新基线（`check` \| `capture`） |
| `adaptive` | | 闭环自适应加压 + 容量拐点探测 + 熔断 |
| `capacity` | | C10k~C100k+ 连接容量与生命周期分级验证 |
| `chaos` | | RST 断链与空闲突发混沌注入 |
| `transaction` | `tx` | `[EXPERIMENTAL]` 会话级事务链（当前等价单请求 run，见 §8） |
| `cluster` | | 集群拓扑状态 / 部署 / 编排（`status\|ping`、`deploy\|sync`、`info`） |
| `doctor` | | 系统与硬件环境健康诊断 |
| `report` | | 从 result.json 生成 HTML/Prometheus/Markdown/Grafana |
| `ui` | `web` | 启动内嵌 Web 控制台与 CI/CD API（默认 8091） |
| `agent` | | 启动常驻 Daemon Agent（默认 9091） |
| `init` | | 生成 `zlbench.toml` 配置模板 |
| `version` | `--version` `-v` | 显示版本（`version --json` 供构建一致性门远端探测） |
| `help` | `--help` `-h` | 显示帮助；`help <子命令>` 显示子命令详细帮助 |

## 2. 通用选项

> 完整列表来自 `Config.parseArgs`；不同子命令只消费其中的相关子集。

### 目标与规模

| 选项 | 默认 | 说明 |
|:---|:---|:---|
| `-c, --connections <int>` | 100 | 总并发连接数 |
| `-s, --streams <int>` | 1 | 每连接并发流（H2/H3）；对 `capacity` 则是 `--scenario` |
| `-P, --pipeline <int>` | 1 | 每连接在飞请求数（H1 Pipeline） |
| `-t, --threads <int>` | CPU 核数 | Worker 线程数 |
| `-d, --duration <time>` | 10s | 压测时长，支持 `10s` / `30s` / `2m` / `1h` |
| `--warmup <time>` | 0 | 计时测量前的预热时长 |
| `--timeout <time>` | 10s | 每连接空闲超时 |
| `-r, --rate <int>` | 0 | 每发压端点的 QPS 限速（0 = 全速） |
| `--global-rate <int>` | — | `run -D` 的 H1/H2/H3 全局 QPS 限速，与 `--rate` 互斥 |
| `--max-conns / --max-concurrency <int>` | | adaptive/capacity 并发上限 |
| `--init-concurrency <int>` | 100 | adaptive 起始并发 |
| `-g, --gradients <list>` | | ladder 并发梯度，逗号分隔（如 `5000,10000,20000`） |
| `--repeat <int>` | 3 | ladder 每档重复次数（>1 输出区间统计） |
| `--cooldown <time>` | | 梯度/步骤间冷却时长 |
| `--interval <time>` | | soak 采样周期 |
| `--step-duration <time>` | 2s | adaptive 每步探测时长 |
| `--backoff <float>` | 0.75 | adaptive 退化时的乘性回退比 |
| `--max-steps <int>` | | 探测最大步数 |

全局 QPS 配额均分给本轮选中的端点，整数余量依次分配给前几个端点。全局配额必须至少等于端点数。单机 `--rate` 作用于整个本地发压进程。

`--json` 的 `offered_load` 输出目标、窗口实发和欠发 QPS。实发沿用协议引擎的 `requests_sent` 记账边界。H1/H2/H3 的 `generator` 包含测量窗口内最忙 worker 的平均 CPU 占用和最大派发延迟，分布式结果在 `nodes` 中保留端点诊断。H3 还记录每轮连接扫描和发送推进调用，以及截止和结束时的首包未提交、UDP 待发包、等待响应和已开始收响应的数量。UDP 项以包为单位，流项以请求为单位。

`failed_latency_stats` 和 `failed_latency_buckets` 记录测量窗内失败请求的原始分布。分布式结果会合并各端点的失败直方图，样本数须等于 `requests_failed`。H1/H2/H3 单机报告的 `measurement_start_unix_ns` 是测量开始的 Unix 时间，`measurement_end_unix_ns` 由开始时间加单调时钟测量时长得到。

H3 的 `h3_scan_productive` 和 `h3_scan_no_udp` 分别统计连接扫描中推进后有或没有 UDP 数据报成功提交的次数。两项之和等于 `h3_connections_driven`。`h3_udp_datagrams_sent` 还包含事件回调等其他路径在测量窗内提交的数据报。

`generator.h3_udp_batches` 统计测量窗内的 UDP 系统调用。用 `h3_udp_datagrams_sent / send_calls` 和 `recv_datagrams / recv_calls` 算每次调用实际收发的包数，分母包含空轮询和失败调用。`send_attempted_datagrams` 包含重复提交，`send_retry_calls` 统计重试上次未完成提交的调用。`send_partial_calls`、`send_eagain_calls`、`send_eintr_calls` 和 `send_error_calls` 分列部分提交及 syscall 错误。`recv_eagain_calls` 单列空轮询，`recv_error_calls` 统计其余接收错误。排空阶段的 UDP 调用不进入这些计数。

`generator.h3_drain_failures` 为 `requests_drained_failed` 中的 H3 请求标注原因及失败前是否收到响应流字节。原因计数与阶段计数各自守恒。尚未成功提交首包的请求由 `h3_at_cutoff` 和 `h3_at_stop` 快照记录。`send_batch_sizes` 和 `recv_batch_sizes` 分别记录每次发送尝试提交的包数和每次成功接收返回的包数，下标 0 对应 1 包，下标 15 对应 16 包。发送分布包含重试和失败调用，接收分布只纳入收到数据报的调用。

H1/H2/H3 的 `--cpu-offset` 按 affinity 掩码中可用 CPU 的顺序偏移。JSON 的 `worker_cpu_ids` 按 worker 编号记录实际绑核结果，`null` 表示未能确认绑定。分布式报告在各 `nodes` 项内记录。进程 CPU 饱和阈值按可用 CPU 数量计算，单个 worker 在足够长的测量窗口持续跑满也会触发饱和判定。

H3 报告保留 `client_retrans_segs` 作为宿主 TCP 诊断，H3 饱和判定使用 CPU、softnet 丢包和文件描述符指标。QUIC 的建连、超时和读写错误仍计入请求有效性判定。

### 协议与地址族

| 选项 | 说明 |
|:---|:---|
| `-p, --proto <h1\|h2\|h3\|ws\|grpc>` | 显式协议（默认按 scheme/端口 auto） |
| `--h1 / --h2 / --h3 / --ws / --grpc` | 协议快捷开关 |
| `-6, --ipv6, --prefer-ipv6` / `-4, --ipv4` | 强制 IPv6 / IPv4 地址族偏好 |
| `--zlstack-dns` / `--dns-resolver <posix\|zlstack>` | DNS 解析走 zlstack 用户态解析器或系统解析器（默认 `posix`） |
| `-b, --bind <ip>` | 源 IPv4 地址绑定（多 IP 打流） |
| `-i, --iface, --interface <name>` | 源网卡名 |
| `--host <ip>` | ui/agent 控制面绑定地址（默认 127.0.0.1；外部绑定需令牌） |
| `--port <int>` | ui（8091）/ agent（9091）监听端口 |

### 请求构造

| 选项 | 说明 |
|:---|:---|
| `-X, --method <METHOD>` | HTTP 方法（默认 GET） |
| `--data / --body <str>` | 请求体（默认把方法置为 POST） |
| `-H, --header <string>` | 自定义请求头，可重复（如 `Authorization: Bearer ...`） |
| `-b`（注意与 bind 复用） | 见上；具体子命令语义以 `--help` 为准 |
| `--payload-size <int>` | 负载大小 |
| `--sock-buf <KB>` | socket 缓冲区 KB（0 = 内核自动；高 BDP 链路调大） |
| `--tfo` / `--tcp-fast-open` | TCP Fast Open |
| `--verify-tls` | 对 https/wss/grpcs 启用证书链校验 + 系统根 + 主机名匹配（HTTP/3 同样生效） |
| `--ca-file <pem>` | HTTP/3 自定义 CA；需与 `--verify-tls` 同用 |
| `--allow-mldsa` | HTTP/3 实验性 ML-DSA-65 证书校验（自签、叶+CA 或中间 CA 链；若服务端下发 OCSP staple 会一并校验）；需同时提供 `--verify-tls` 与 `--ca-file` |
| `--crl-file <pem>` | HTTP/3 ML-DSA CRL 吊销检查（PEM/DER）；需同时提供 `--verify-tls`、`--allow-mldsa` 与 `--ca-file` |

### 分布式与集群

| 选项 | 说明 |
|:---|:---|
| `-D, --distributed` | 跨所有集群节点 & VIP 编排发压 |
| `--nodes <ip1,ip2,...>` | 按 ssh_host IP 过滤集群节点 |
| `--start-at-ns <int>` | T0 纳秒发射屏障时间戳 |
| `--cpu-offset <int>` | Worker 亲和起始 CPU 核 ID |
| `--max-tasks <int>` | agent 单进程并发任务数（默认 1，上限 16；env `ZLBENCH_AGENT_MAX_TASKS`） |

### 输出与导出

| 选项 | 说明 |
|:---|:---|
| `--json` | 机器可读 JSON 指标报告 |
| `--latency` | 打印详细分位延迟表 |
| `--timeseries <path>` | 客户端区间时序导出（`.csv` / `.jsonl`：qps,requests/errors/success、p50,p99,rss,fds,cpu 等）；`report` 子命令中作为 `--pair-output` 的客户端 JSONL 输入 |
| `--server-mgmt-socket <path>` | 采样 zlstack 管理面 UDS（`show app-runtime-json`），需服务端在跑 |
| `--server-stats-output <file>` | 写入最终服务端 app-runtime 采样 JSON |
| `--server-timeseries <file>` | 周期性写入服务端 app-runtime JSONL |
| `--pair-output <file>` | 将客户端 `--timeseries` JSONL 窗口与服务端 `--server-timeseries` 采样按时间配对输出（`report` 子命令要求同时提供两者） |
| `--artifact-index <file>` | 写入 JSON manifest（运行元数据、结果摘要、关联产物路径） |
| `--timeseries-spool <path> <bytes>` | 时序边写边落盘的上限字节数，同时打开直方图列 |
| `--timeseries-histogram` | 时序里额外输出区间直方图列 |
| `--live-stderr` | 压测中把实时进度打到 stderr |
| `--html <file>` | 独立交互式 HTML 报表 |
| `--prom / --export-prometheus <file>` | Prometheus OpenMetrics |
| `--md / --markdown <file>` | CI/CD PR 摘要 Markdown |
| `--csv <file>` | CSV 导出 |
| `--junit <file>` | JUnit XML 导出 |
| `--grafana-dashboard` | 输出预配置 Grafana Dashboard JSON |
| `-o <file>` | 输出文件（视子命令而定） |
| `-C, --config <file>` | TOML 配置文件（默认 `zlbench.toml`） |

### 门禁行为

| 选项 | 说明 |
|:---|:---|
| `--sla-p99 <ms>` | P99 延迟上限（默认 50ms） |
| `--tolerate-errors` | 继续计数但放宽 fail-closed 门禁 |
| `--keep-going` | ladder 某档 SLA 失败后继续跑更高档（覆盖 `[ladder] stop_on_fail`） |
| `--seed <int>` | 随机种子（混沌/模板变量可复现） |
| `-f, --force` | 强制（如 cluster deploy 覆盖） |

## 3. URL 解析（`ParsedUrl.parse`）

支持 scheme：`http` / `https`(TLS) / `ws` / `wss`(TLS) / `grpc` / `grpcs`(TLS)。
自动剥离端口（默认 80，https/wss/grpcs 用对应默认端口）、保留 path。
IPv6 字面量支持 `[::1]` 语法（`is_ipv6` 标志）。

```
https://192.168.2.148:8443/api/test
  → scheme=https  host=192.168.2.148  port=8443  path=/api/test  is_tls=true
```

协议枚举 `Protocol` 接受：`h1|http1|http/1.1`、`h2|http2|http/2`、
`h3|http3|http/3`、`ws|websocket`、`grpc`、`auto`（大小写不敏感）。

## 4. 时长与梯度解析

- `parseDuration`：`10s` / `2m` / `1h` → 秒（f64）。
- `parseGradients`：`5000,10000,20000` → `[]usize`。

## 5. 配置文件（`zlbench.toml`）

`init` 生成模板；字段分组如下（完整逐字段、默认值与校验规则见 [配置参考](13-config-reference.md)）：

| 段 | 关键字段 |
|:---|:---|
| `[target]` | `url`、`ip`、`port`、`protocol`（h1/h2/h3/auto）、`iface`、`ports[]`（多端口分流） |
| `[cluster]` | `bind_ip`、`hosts[]`、`[[cluster.generators]]`（每节点 `ip` + `vips[]`，用于 6-IP 打流） |
| `[ladder]` | `gradients[]`、`duration_s`、`cooldown_s`、`threads`、`streams`、`repeat`、`stop_on_fail` |
| `[soak]` | `duration_s`、`interval_s`、`concurrency`、`cooldown_s`、`max_rss_growth_pct`、`endpoint_min_qps` |
| `[sla]` | `min_qps`、`max_p99_ms`、`max_error_rate` |
| `[baseline]` | `file`、`qps_regression_pct`、`p99_regression_pct`、`max_error_rate_pct` |
| `[adaptive]` | `init_concurrency`、`max_concurrency`、`step_duration_s`、`cooldown_s`、`backoff_ratio`、`max_p99_ms`、`circuit_breaker_error_rate`、`max_steps`（模板未列但解析器支持，见 [配置参考](13-config-reference.md) §7） |
| `[cluster]` 高级 | `ssh_user`、`remote_bin`、`agent_mode`、`agent_port`、`sha_check`、`host_key_policy`（见 [配置参考](13-config-reference.md) §2） |

> `-C/--config` 由 `parseArgs` 自身消费，会从子参数中摘干净，避免 `cluster deploy -C file`
> 把 `-C` 误当成"要分发的本地二进制路径"。

## 6. 环境变量

| 变量 | 用途 |
|:---|:---|
| `ZLBENCH_API_TOKEN` | ui/agent 控制面鉴权令牌；未设置时非回环绑定 fail-closed 拒绝启动（退出码 2） |
| `ZLBENCH_INSECURE_UNAUTH_BIND` | 设为 `1` 时显式旁路未鉴权非回环绑定的启动拒绝（仅限可信内网，告警） |
| `ZLBENCH_TARGET_ALLOWLIST` | 派发目标白名单（逗号分隔，支持 `host`、`host:port`、`10.*`、`*`） |
| `ZLBENCH_AGENT_MAX_TASKS` | agent 并发任务数（等价 `--max-tasks`） |
| `ZLBENCH_AGENT_HOST` | agent 绑定地址（systemd env 场景） |
| `ZLBENCH_MAX_CONCURRENT` | WebUI 并发上限（默认 64） |
| `ZLBENCH_JOB_STORE` | 任务历史落盘路径（重启不丢） |
| `ZLBENCH_WEBUI_DIR` | WebUI 静态资源目录覆盖 |
| `ZLBENCH_SUT_SHA` | 被测系统版本 sha（写进报告元数据） |

## 7. 退出码约定（fail-closed）

| 码 | 含义 |
|:---|:---|
| `0` | 成功且 SLA/基线达标 |
| `1` | 一般错误（参数、IO、远端构建不一致 `RemoteBuildMismatch` 等） |
| `2` | **门禁失败 / fail-closed**：SLA 违规、样本无效（`agg.valid=false`，如客户端饱和）、transaction 传入 `steps` 被拒等 |

> CI 集成利用退出码 2 阻断流水线；REST API 用 HTTP 412 表达同一语义。

## 8. `transaction` 的现状

`zlbench transaction`（`tx`）当前为原型：步骤解析与 JSON 字段提取已在
`scenarios/transaction.zig` 就绪，但多步串联尚未接入执行引擎——`transaction` 目前
等价于单请求 `run`，传入 `{"steps": ...}` 会被 fail-closed 拒绝（退出码 2），
不会把单请求指标当成事务链指标。详见 [已知限制](12-known-limitations.md)。
