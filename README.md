# zlbench

> 状态：CURRENT（2026-12-11 源码核查）。`src/` 103 个 `.zig`、32,130 行；顶层测试 250 项命名
> + 2 项匿名（静态声明数）；Wiki 24 页。

用 Zig 0.16 写的压测客户端。单个二进制，支持 HTTP/1.1、HTTP/2、HTTP/3（实验性）、
WebSocket、gRPC；可以单机跑，也可以由一台控制机通过 agent 在多台发压机上同时起压。
带 SLA 判定的接口用 HTTP 状态码返回结果，便于接进 CI。

运行时不需要 Python 或 shell 脚本。仓库里的 `scripts/` 是测试用门禁脚本，`ci/` 是给外部
项目用的流水线模板，两者都不参与运行时。完整文档见 [docs/wiki/Home.md](docs/wiki/Home.md)。

---

## 目录结构

```
zlbench/
├── build.zig                          # Zig 0.16 构建脚本
├── build.zig.zon                      # 依赖声明 (zlcore, zlquic)
├── zlbench.toml                       # 压测配置
├── zlbench.toml.example               # 配置模板
├── zig-out/bin/zlbench                # zig build 生成的可执行文件
│
├── src/
│   ├── main.zig                       # 命令行入口，按子命令分发
│   ├── lib.zig                        # 模块聚合，供测试与嵌入复用
│   ├── cli.zig                        # 参数解析入口（parseArgs）
│   ├── cli_args.zig                   # 选项消费
│   ├── cli_parse.zig                  # URL / 协议 / 时长解析
│   ├── cli_help.zig                   # --help 文本
│   ├── signals.zig                    # SIGINT/SIGTERM 置位，场景在 tick 点收尾
│   ├── os_paths.zig                   # 路径与环境变量定位
│   ├── swallowed.zig                  # 吞错计数点，避免静默异常
│   ├── config/
│   │   ├── config.zig                 # 配置结构、校验、endpoint 展开
│   │   ├── toml.zig                   # TOML 解析器
│   │   └── zlbench.toml.template      # init 模板（编译期嵌入）
│   ├── engine/
│   │   ├── conn_fsm.zig               # H1/H2/H3 共用连接生命周期
│   │   ├── worker.zig                 # Worker 线程主体（epoll + 指标发布）
│   │   ├── http1.zig + http1/         # HTTP/1.1 连接池与 pipeline
│   │   ├── http2.zig + http2/         # HTTP/2 帧、流控、槽位、诊断
│   │   ├── http3.zig + http3/         # HTTP/3（zlquic native 引擎）
│   │   ├── websocket.zig              # WebSocket (RFC 6455)
│   │   ├── grpc.zig                   # gRPC：5 字节 Envelope + Protobuf
│   │   └── csys.zig                   # C 系统调用薄封装
│   ├── proto/
│   │   ├── address.zig                # IPv4/IPv6 解析（含 [::1]）
│   │   ├── websocket_frame.zig        # RFC 6455 帧与握手
│   │   ├── protobuf.zig               # Protobuf 编解码与 gRPC 帧
│   │   ├── hpack.zig                  # HTTP/2 HPACK
│   │   ├── qpack.zig / qpack_dyn.zig  # HTTP/3 QPACK 静态表与解码动态表
│   │   ├── quic_client_tls.zig        # zlquic 客户端 TLS 的再导出
│   │   ├── quic_peer_verify.zig       # QUIC 对端证书校验
│   │   └── http_request.zig           # 控制面请求读取，超上限 413
│   ├── scenarios/
│   │   ├── runner.zig                 # 统一执行抽象与协议路由（run 入口）
│   │   ├── ladder.zig                 # 并发阶梯扫描与 SLA 门禁
│   │   ├── soak.zig                   # 长稳压测与周期采样
│   │   ├── baseline.zig               # 基线保存与回归对比
│   │   ├── adaptive.zig               # AIMD 加压找拐点
│   │   ├── capacity.zig               # 连接数分级验证
│   │   ├── chaos.zig                  # RST 与空闲突发注入
│   │   ├── template.zig               # 动态模板变量
│   │   └── transaction.zig            # 多步事务解析（原型，未接线）
│   ├── agent/
│   │   ├── agent.zig                  # 启动与子命令入口
│   │   ├── agent_rpc.zig / agent_http.zig
│   │   ├── agent_task.zig / agent_task_spec.zig
│   │   ├── agent_lifecycle.zig / agent_state.zig
│   │   └── sample_spool.zig           # 长稳采样缓存与游标补拉
│   ├── orchestrator/
│   │   ├── cluster.zig                # 分布式编排主流程
│   │   ├── cluster_agent.zig / cluster_deploy.zig / cluster_start.zig
│   │   ├── cluster_live.zig / cluster_result.zig / cluster_types.zig
│   │   ├── cluster_worker.zig / cluster_worker_exec.zig
│   │   ├── agent_cluster.zig          # agent 集群调度与聚合
│   │   └── remote_args.zig / remote_exec.zig
│   ├── doctor/
│   │   └── doctor.zig                 # NUMA、大页、NIC 队列与 sysctl/ulimit 检查
│   ├── report/
│   │   ├── report.zig                 # 报表聚合与 Grafana 模板
│   │   ├── html.zig                   # 单文件 HTML 报表，图表内嵌 SVG
│   │   ├── markdown.zig               # Markdown 摘要表格
│   │   ├── prometheus.zig             # Prometheus / OpenMetrics（含直方图桶）
│   │   ├── csv.zig                    # CSV / JUnit 导出
│   │   └── timeseries.zig             # 区间时序落盘（CSV/JSONL）
│   ├── stats/
│   │   ├── metrics.zig                # 对外再导出
│   │   ├── metrics_types.zig          # LatencyHistogram / HistogramSnapshot
│   │   ├── metrics_worker.zig         # 每 worker 计数
│   │   ├── metrics_aggregate.zig      # 多 worker / 多节点聚合
│   │   ├── stdout.zig                 # --json 输出通道
│   │   ├── environ.zig                # 环境元数据与 run_id
│   │   ├── procsample.zig             # /proc 采样（RSS/fd/CPU tick/drop/重传）
│   │   ├── saturation.zig             # 发压端饱和判定
│   │   ├── affinity.zig               # CPU 亲和
│   │   ├── ddsketch.zig               # DDSketch 分位
│   │   └── time.zig                   # 时钟与休眠封装
│   ├── security/
│   │   └── guard.zig                  # 回环判定、常量时间令牌比较、目标白名单
│   ├── webui/
│   │   ├── webui.zig                  # startServer：监听、accept、线程派发
│   │   ├── routes_dispatch.zig        # 请求读取、鉴权、路径分发
│   │   ├── routes.zig                 # 集群、状态、WS、提交、阻塞式压测
│   │   ├── routes_jobs.zig            # Job 列表/详情/证据/导出（读侧）
│   │   ├── jobs.zig / job_spec.zig    # 任务状态机与提交体解析
│   │   ├── job_store.zig              # 任务落盘（append-only，按 job_id 回放）
│   │   ├── live_aggregate.zig         # 实时指标聚合（WS 推送）
│   │   ├── preflight.zig              # 分布式端点预检
│   │   ├── soak_report.zig            # 长稳区间报告与判定
│   │   ├── cli_import.zig             # 导入 CLI 文本日志
│   │   ├── http_util.zig              # 收分片、鉴权、响应封装、静态资源
│   │   ├── futex.zig                  # 跨线程 futex 互斥量
│   │   ├── static.zig                 # 嵌入式 SPA（assets/ 为单一来源）
│   │   └── assets/                    # index.html / styles.css / js/*
│   └── tests/
│       └── integration_test.zig
│
├── scripts/                           # 测试用门禁脚本，不参与运行时
│   ├── test_cli_gate.py               # CLI/JSON 正确性门禁
│   ├── test_integration.sh            # HTTP/2 端到端门禁（nginx TLS）
│   ├── test_h1_keepalive_close.sh     # HTTP/1.1 服务端收链回归
│   ├── test_h1_drain.py               # H1 测量截止排空回归
│   ├── test_release_smoke.sh          # Release 冒烟（独立 prefix，不覆盖 Debug 产物）
│   ├── test_controlplane_security.sh  # 控制面安全门禁
│   ├── test_exporters.sh              # 导出器解析门禁（CSV/JUnit/Prom）
│   ├── test_webui_recovery.py         # 作业落盘恢复与样本回放
│   ├── test_history_rotation.py       # 历史轮转与固定基线
│   ├── test_ssh_recovery.py           # SSH 发压时钟恢复与取消
│   ├── install_zlbench_units.sh       # 安装 systemd 单元
│   ├── systemd/                       # zlbench-{ui,agent}.service 与 env 模板
│   ├── fixtures/                      # 门禁用固定输入
│   ├── h3_interop_smoke.sh            # H3 与 aioquic 的互操作冒烟（非门禁）
│   └── h3_aioquic_server.py           # 上述冒烟用的 aioquic 服务端
│
├── ci/                                # 外部项目 CI 集成
│   ├── curl_perf_gate.sh              # cURL 门禁脚本
│   ├── github-action-perf-gate.yml    # GitHub Actions 模板
│   └── gitlab-ci-perf-gate.yml        # GitLab CI 模板
│
├── plugins/                           # 被测服务调优与接入说明
│   ├── nginx/README.md
│   ├── envoy/README.md
│   ├── generic_http/README.md
│   └── zlstack/README.md
│
└── docs/
    ├── index.md
    └── wiki/                          # 文档正文
```

---

## 功能现状

| 能力    | 现状                                                                                        | 限制                                                                                                           |
| :------ | :------------------------------------------------------------------------------------------ | :------------------------------------------------------------------------------------------------------------- |
| 协议    | HTTP/1.1、HTTP/2、WebSocket、gRPC 可用；H1/H2 经 nginx 集成门禁验证                         | HTTP/3 为实验性：手写 QPACK（静态表编码 + 动态表解码），只与 aioquic 做过静态表互操作冒烟，不纳入硬门禁 |
| 双栈    | IPv4/IPv6 原生套接字，支持 `[::1]` 字面量与 DNS 双栈解析                                    | 用 `-4`/`-6`/`--ipv4`/`--ipv6` 指定偏好                                                                        |
| 事务链  | 步骤解析与 JSON 字段提取已在 `scenarios/transaction.zig` 实现                               | 未接入执行引擎：`zlbench transaction` 等价于单请求 `run`，传 `{"steps":...}` 会被 fail-closed 拒绝（退出码 2） |
| 分布式  | 两种模式：agent 常驻进程 RPC 调度；或 SSH 拉进程。T0 屏障用墙钟给各发压端下发同一个发射时刻 | 聚合 QPS/分位为各节点窗口值的加权合并，是近似值，非全局重算（`cluster.zig` 注释已标注）                        |
| 自适应  | `adaptive` 用 AIMD 加压，拐点后按 70% 并发给安全容量                                        | 单项并发上限由 `--max-conns` 控制                                                                              |
| 报表    | HTML、Markdown、Prometheus、CSV、JUnit、Grafana JSON、时序 CSV/JSONL、终端                  | HTML 无外部 CDN 依赖；分布式下时序导出与饱和检测自动跳过并告警                                                 |
| WebUI   | 单二进制内置 HTTP 服务，可提交、终止、看实时指标与日志                                      | 默认只监听 `127.0.0.1`；跨机建议设 `ZLBENCH_API_TOKEN` 并显式 `--host`，未设令牌只告警且写操作不鉴权           |
| CI 门禁 | 同步接口 `POST /api/v1/benchmark` 与异步作业 `/api/v1/jobs`；SLA 通过返回 200，违规返回 412 | 412 即 fail-closed，调用方据状态码中断流水线                                                                   |

WebUI 的同步和异步入口接受相同的任务参数。支持吞吐压测 `scenario: "blast"` 和持续压测 `scenario: "soak"`。持续压测入口可从 `GET /api/scenarios` 载入 TOML 中的时长、并发和 SLA。长稳报告按 `[soak]` 的 `interval_s` 汇集各发压端的连续采样，显示区间 QPS、请求错误率、RSS、FD 数和首次超限。分布式长稳只用所有选定端点的对齐区间判定集群 `min_qps`。可在 `[soak]` 中配置 `endpoint_min_qps` 单独检查各端点，默认 0 表示关闭。错误率和 `max_rss_growth_pct` 继续逐端点检查。历史页和 `GET /api/v1/jobs/<id>/soak` 保留最近 128 个明细点，并为每个端点保留最多 32 个覆盖全程采样的趋势桶，记录最低区间 QPS 和资源峰值。

长稳 `soak_verdict` 为 `PASS`、`FAIL` 或 `INCOMPLETE`。`overall_sla_pass` 保留整轮 SLA 判定。同步接口仅在整轮 SLA 和长稳判定都通过时返回 HTTP 200，长稳失败或证据不足返回 HTTP 412。HTML 和 Markdown 导出也显示长稳判定、整轮 SLA 和超限或缺样证据。新版本 Agent 可按游标补拉错过的区间，任务完成时会先取回终态尾段再判定。Agent 按任务保留采样，`ZLBENCH_AGENT_SAMPLE_MAX_BYTES` 默认 64 MiB，`ZLBENCH_AGENT_SAMPLE_TTL_SECONDS` 默认 3600 秒。任务结束后达到保留期或任务槽被复用时释放采样。触及容量上限或保留期时，Agent 返回缺样原因。

可通过 `proto` 选择协议，通过 `verify_tls`、`prefer_ipv6` 和 `dns_resolver` 配置传输与解析。分布式任务使用启动 WebUI 时加载的 TOML 配置和请求中的 `nodes` 筛选。同步任务的样本无效或 SLA 未达标时返回 412。同步响应和异步任务详情都包含 `sample_valid` 与 `validity_reason`。

历史页支持按发压端点筛选，实时和历史端点报告均可按列排序。历史对比展示已保存的发压端点、传输和 SLA 配置。新任务重启后可从历史页查看配置并提交复跑。`POST /api/v1/jobs/<id>/rerun` 复用现有鉴权、目标检查和分布式预检，并分配新任务 ID。历史配置缺失或分布式端点、顺序及传输设置变化时返回 409。

使用 `POST /api/stop?job_id=<id>` 取消指定的活动任务。接口接受取消后，任务在收尾结束时转为 `CANCELLED`。活动任务 ID 可从 `GET /api/status` 获取。

---

## 编译与常用命令

```bash
# 调试编译
zig build

# 发布构建
zig build -Doptimize=ReleaseFast

# 单元与集成测试
zig build test --summary all
```

```bash
# 1. 定并发压测
zlbench http://192.0.2.10:8080/

# 2. 分布式发压（6000 并发，走 agent）
zlbench run -D -c 6000 http://192.0.2.10:8080/
#    加 --json 时，除聚合字段外还输出 "nodes" 数组：每个 endpoint 一行
#    {host, bind_ip, conns, success, qps, p99_ms, requests_sent/completed/failed,
#     status_2xx, errors_connect/timeout/read_write, error_msg}，
#    各节点计数之和与聚合值守恒，供 CI 定位劣化节点（单机 run --json 不含该字段）。

# 3. 并发阶梯扫描与 SLA 门禁 (5k, 10k, 20k)
#    每档默认 repeat=3，输出 mean ± 95%CI，相邻档 CI 重叠时判为噪声平台
zlbench ladder -D -g 5000,10000,20000 http://192.0.2.10:8080/

# 3b. 单机压测并导出区间时序（每秒 QPS/P50/P99/RSS/fd/CPU）
zlbench run -c 512 -d 60s --timeseries run.csv http://192.0.2.10:8080/

# 4. AIMD 加压找拐点，SLA 断崖时停止
zlbench adaptive -D --max-conns 50000 http://192.0.2.10:8080/

# 5. 连接容量分级验证
zlbench capacity -D -c 10000 http://192.0.2.10:8080/

# 6. 集群状态与部署
zlbench cluster status
zlbench cluster deploy

# 7. 环境体检
zlbench doctor -D

# 8. 启动 WebUI 与 API（默认端口 8091，默认只监听 127.0.0.1）
zlbench ui --port 8091
#    跨机访问：先 export ZLBENCH_API_TOKEN=<token>，再显式 --host
ZLBENCH_API_TOKEN=<token> zlbench ui --port 8091 --host 0.0.0.0

# 9. HTTP/3 基线固化：固定负载 → 保存原始 JSON → 生成回归基线
#    默认 1000 连接 × 10 streams × 60s；输出到 <repo>/benchmarks/h3/
../scripts/capture_h3_baseline.sh https://192.0.2.10:8443/
#    可用 H3_CONNECTIONS / H3_STREAMS / H3_DURATION / H3_WARMUP 覆盖；
#    H3_BASELINE_CHECK=1 时用刚生成的基线做 fail-closed 回归门禁
```

---

## CI 集成

外部项目在自己的流水线里调 `POST /api/v1/benchmark`，用返回码判断是否放行。

### cURL 门禁脚本（`ci/curl_perf_gate.sh`）

```bash
# 语法: bash ci/curl_perf_gate.sh <项目名> <目标URL> <并发数> <持续时间s> <P99延迟上限ms>
ZLBENCH_HOST="http://192.0.2.11:8091" bash ci/curl_perf_gate.sh \
  payment-service http://192.0.2.10:8080/pay 2000 10 20
```

P99 超过上限或 QPS 不达标时，接口返回 `HTTP 412`，脚本退出码 `2`，调用方据此中断流水线。

### GitHub Actions（`ci/github-action-perf-gate.yml`）

```yaml
name: Performance SLA Gate
on: [pull_request]

jobs:
  zlbench-gate:
    runs-on: ubuntu-latest
    steps:
      - name: Trigger ZLBench Performance Gate
        run: |
          RESP=$(curl -s -w "\n%{http_code}" -X POST http://192.0.2.11:8091/api/v1/benchmark \
            -H "Content-Type: application/json" \
            -d '{
              "project": "${{ github.repository }}",
              "url": "http://192.0.2.10:8080/",
              "concurrency": 2000,
              "duration_s": 10,
              "sla_p99_ms": 20
            }')
          HTTP_CODE=$(echo "$RESP" | tail -n1)
          if [ "$HTTP_CODE" -ne 200 ]; then
            echo "Performance SLA gate failed (HTTP $HTTP_CODE)"
            exit 1
          fi
```

### GitLab CI（`ci/gitlab-ci-perf-gate.yml`）

```yaml
performance-gate:
  stage: test
  image: curlimages/curl:latest
  script:
    - |
      curl -f -s -X POST http://192.0.2.11:8091/api/v1/benchmark \
        -H "Content-Type: application/json" \
        -d '{
          "project": "'"$CI_PROJECT_NAME"'",
          "url": "http://192.0.2.10:8080/",
          "concurrency": 1000,
          "duration_s": 10,
          "sla_p99_ms": 20
        }'
```

---

## systemd 长驻部署

agent（发压机）与 ui（控制机）由 systemd 管生命周期，日志交给 journald：

```bash
# 控制机装 ui + agent，发压机只装 agent
sudo bash scripts/install_zlbench_units.sh --component both
sudo bash scripts/install_zlbench_units.sh --component agent --no-start
```

- 参数只放 env 文件：`/etc/zlbench/zlbench-{ui,agent}.env`。安装器从 `scripts/systemd/*.env.example`
  生成，权限强制 0600；文件已存在但权限过宽时安装直接失败退出（里面有 token）。
  单元里 `Environment=` 给默认值、`EnvironmentFile=` 覆盖，`ExecStart` 不带密钥
  （命令行会被 `ps` / `systemctl show` 读到）。
- 单元默认 `127.0.0.1`。跨机互联要显式改 `ZLBENCH_AGENT_HOST` 并配 `ZLBENCH_API_TOKEN`；
  未设令牌时进程仍启动，只打印 `[WARN]`，控制面处于未鉴权状态（仅限可信内网）。这条策略只在代码里实现，单元不复制。
- `StateDirectory` + `WorkingDirectory=/var/lib/zlbench-{ui,agent}`，报表与任务历史
  （`ZLBENCH_JOB_STORE`）落在状态目录，重启不丢。单元带 `ProtectSystem=full`/`PrivateTmp`/
  `NoNewPrivileges`，在此环境下 agent 仍能派生 engine 子进程出指标。
- 停机：`KillSignal=SIGTERM` + `TimeoutStopSec=30`。agent 收到信号后给每个在跑任务槽打停止
  标记并有界排空（8s 预算，每 100ms 检查一次），线程在 tick 点落终态、输出部分报表；日志写明
  `已通知 N 个在跑任务收尾（未排空 M 个）`，M>0 表示有数据没落盘。
- 排障：`journalctl -u zlbench-agent -f`、`systemctl status zlbench-agent`；改参数用
  `systemctl edit` 或改 env 文件后 `systemctl restart`。
- 二进制路径：单元写死 `/usr/local/bin/zlbench`（与 `cluster deploy` 下发的文件一致）。
  `ProtectHome=true` 的服务跑指回 `/root` 的软链接会报 `203/EXEC`，安装器因此优先复用已存在的
  `/usr/local/bin/zlbench`，缺失时才从 `--bin` 拷贝。

---

## 选择发压端点

在 WebUI 打开分布式模式后，可逐个选择源 IP、选择某台主机的全部源 IP，或选择本机用户态节点。总并发按选中端点分配，至少每个端点一条连接。同一 Agent 同时运行多个源 IP 时，`--max-tasks` 需覆盖选中的端点数。

API 的 `nodes` 和 CLI 的 `--nodes` 均接受 `local`、主机名和 `endpoint:<主机>@<源IP>`。主机名选中该主机的全部已配置端点，精确 ID 可从 `GET /api/cluster/nodes` 获取。

WebUI 的手动预检与同步、异步 API 提交共用检查逻辑。提交分布式任务时，控制台会重新检查所选端点。明显失败时返回 HTTP 409 和逐端点原因，不创建任务。预检整体等待预算为 5 秒，由最多 8 个全局后台线程并行检查。旧 Agent 未提供绑址或容量信息时显示「未验证」，实际任务槽仍由 Agent 派发时核定。

SSH 发压端在 `zlbench version --json` 声明 `ssh_live_telemetry: 1` 时上报运行阶段、区间指标和延迟直方图。未声明该能力的版本继续返回最终报告。SSH 子进程继承控制台的环境，支持通过 `SSH_AUTH_SOCK` 使用已加载的密钥。

控制台用 SSH 版本探测和 Agent 状态响应中的墙钟时间估计偏差区间。SSH 发压任务在同一会话里每 3 秒复测，计时从会话就绪后开始。端点表显示时钟已验证、超限或证据不足。发压端之间或相对控制端的偏差区间能确认超过 150ms 时，暂停集群实时汇总，并显示偏差范围。即使偏差后来恢复，该轮完成时仍会按 `generator_clock_skew` 标记样本无效，最终 SLA 判失败。端点实时采样与任务终态报告仍可用。检测到控制端墙钟跳变时丢弃本次探测。偏差证据不足时，现有测量窗口校验继续生效。

---

## 安全与实现边界

- **TLS 证书校验默认关闭**：压测常针对自签名端点，默认不校验证书。对 `https`/`wss`/`grpcs`
  目标传 `--verify-tls` 启用证书链校验 + 系统根证书 + 主机名匹配；未启用时运行前打印告警。
  HTTP/3 同样支持 `--verify-tls`；实验性 ML-DSA-65 证书（自签、叶+CA 或中间 CA 链）需额外传
  `--ca-file <pem>` 与 `--allow-mldsa`，服务端下发 OCSP staple 时一并校验；`--crl-file <pem>`
  启用 CRL 吊销检查。
- **控制面默认回环**：`zlbench ui` 与 `zlbench agent` 默认只监听 `127.0.0.1`。
  显式 `--host` 绑定非回环地址却未设置 `ZLBENCH_API_TOKEN` 时只打印 `[WARN]` 并继续启动，
  此时写操作不做鉴权。`--host` 同时作用于 ui 与 agent。
- **Agent 并发任务数可配**：`zlbench agent --max-tasks <N>`（或 `ZLBENCH_AGENT_MAX_TASKS`，
  默认 1，上限 16）允许单个 agent 同时承载 N 个任务，每个任务占独立任务槽。
  额度用满时 `task/dispatch` 返回 429（带 `busy_tasks`/`max_tasks`，不排队）。
  派发响应带 `task_id`，`task/status?task=<id>` 与 `task/stop?task=<id>` 可精确寻址；
  不带 id 的 status 读「最近一次分配的槽」，`max_tasks=1` 时与单槽实现等价。
- **REST API 鉴权**：设置 `ZLBENCH_API_TOKEN` 后，所有写操作端点要求
  `Authorization: Bearer <token>`（或 `X-API-Token`），比较为常量时间
  （`security/guard.zig::tokenEquals`）。未配置令牌时仅回环可达。
- **目标白名单**：`ZLBENCH_TARGET_ALLOWLIST`（逗号分隔，支持 `host`、`host:port`、`10.*`
  前缀通配、`*`）收敛可派发目标；无论白名单如何配置，云元数据与链路本地地址
  （`169.254.0.0/16`、`fe80::/10`、`metadata.google.internal` 等）始终拒绝。UI 与 Agent
  的派发路径过同一道校验，拒绝原因原样回传（`target rejected: ...`）。该门禁由
  `scripts/test_controlplane_security.sh` 覆盖，断言清单以脚本输出为准。
- **命令注入防护**：`cluster` 的 ssh/scp 下发前对目标 URL 做白名单校验
  (`isSafeUrlForShell`)，含 shell 元字符的输入直接拒绝。
- **IPv6 双栈**：全引擎（H1/H2/H3/WebSocket/gRPC + capacity/chaos）统一用
  `sockaddr_storage` + 真实 `socklen_t`，支持 `[::1]` 字面量、DNS 双栈解析、`-6`/`-4` 偏好。
- **HTTP/3 为实验性，不进硬门禁**：客户端用自写 QPACK，请求头用静态表编码，响应头支持
  动态表解码方向（`proto/qpack_dyn.zig`，不做插入与 Section Ack）。
  已用 `scripts/h3_interop_smoke.sh` + aioquic（内部为 pylsqpack 严格解码器）做互操作冒烟：
  静态表编码的请求 HEADERS 可被对端解出（4 个伪头逐字正确），该轮双向零失败、零超时。
  该冒烟只覆盖单响应形态、本机回环、不校验证书这一条方向；trailers、push、DATAGRAM、
  连接迁移等未实现也未验证。与严格服务端排查互通问题时，可设 `ZLBENCH_H3_QPACK_CAP0=1`
  令客户端宣告 `QPACK_MAX_TABLE_CAPACITY=0`。生产关键路径用 H1/H2。
- **分布式聚合口径**：多 Agent 指标按各节点窗口内 QPS/分位数加权合并，是近似估计，
  非全局精确重算（`cluster.zig` 源码注释已标注）。

---

## 度量口径

| 能力              | 实现                                                                                                                                                 | 用途                                                                                       |
| :---------------- | :--------------------------------------------------------------------------------------------------------------------------------------------------- | :----------------------------------------------------------------------------------------- |
| run_id 与元数据   | `stats/environ.zig`：git sha（build 期注入，`-Dgit-sha=`）、CPU 型号/核数、内核版本、关键 sysctl、随机种子                                           | 把「升级后 P99 变差」定位到具体提交与机器                                                  |
| 区间时序          | `--timeseries <file.csv\|.jsonl>`：每秒一行 `qps/requests/errors/bytes/p50/p99/rss_kb/fds/cpu_pct`                                                   | 总平均值会掩盖抖动；HTML 报表同时画吞吐与区间 P99                                          |
| 区间分位          | `metrics.HistogramSnapshot`（3 槽轮转 + seq 校验）逐 worker 发布快照，相邻快照逐桶饱和相减；首个区间以空基线计算                                     | 累积分位会把早期的坏数据稀释进后续每一行，丢失「何时开始劣化」                             |
| 发压端饱和检测    | `stats/saturation.zig`：CPU 连续 2 个区间 ≥98%×核数、softnet drop ≥1000/s、TCP 重传 ≥0.5%、fd ≥95% rlimit 任一 critical                              | 先撞墙的可能是发压机；饱和时该样例标为 `valid=false`、`validity_reason=client_*_saturated` |
| 重复与置信区间    | `ladder` 默认 `repeat=3`，小样本用 t 分布（n=2→12.706, n=3→4.303, …）算 `mean ± 95%CI`，相邻档判 `improvement / plateau / regression / undetermined` | 单次测量分不清真实变化和跑动噪声；CI 半宽 >25% 均值时一律 `undetermined`                   |
| Prometheus 直方图 | `report --prom` 输出 `zlbench_latency_ms_bucket{le=...}` / `_sum` / `_count`（累积桶）                                                               | 只有分位数标量时无法跨实例聚合，也无法用 `histogram_quantile()` 复核                       |

分布式模式下各节点只做本地区间采样，`--timeseries` 与饱和检测自动跳过并告警；聚合分位为加权近似。

---

## 报表导出

- HTML：`zlbench report result.json --html report.html`
- Prometheus：`zlbench report result.json --prom metrics.prom`
- Markdown 摘要：`zlbench report result.json --md summary.md`
- Grafana Dashboard：`zlbench report --grafana-dashboard > dashboard.json`
