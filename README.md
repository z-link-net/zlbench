# ZLBench: 商业级全协议原生高并发压测与自动化质量门禁平台

> 📖 **Repo Wiki / 文档索引**：完整文档导航见 [docs/Home.md](docs/Home.md)。

`zlbench` 是纯 **Zig 0.16** 原生开发的高性能商业级全协议压测与容量质量门禁引擎。**彻底剔除所有外部 Python 与 Shell 脚本依赖**，以单个独立编译、零依赖的高性能二进制，提供对标 `wrk`（HTTP/1.1）与 `h2load`（HTTP/2）的极速压测能力，并内建分布式集群调度、自适应闭环拐点探测、现代可视化大屏与面向外部项目 CI/CD 流程的自动化门禁 REST API。

> **口径说明**：`zlbench` **运行时二进制零外部脚本依赖**；仓库另在 `scripts/` 下提供纯测试用途的 CI 门禁（`test_cli_gate.py`、`test_integration.sh`、`test_h1_keepalive_close.sh`、`test_controlplane_security.sh`、`test_release_smoke.sh`、`test_exporters.sh`）与一个 HTTP/3 第三方互操作冒烟（`h3_interop_smoke.sh` + `h3_aioquic_server.py`，需 Python 依赖、不入门禁），以及 `ci/` 下的跨项目流水线集成模板，这些**不参与产品运行时**。

---

## 平台架构全景

```
zlbench/
├── README.md                          # 产品级商业平台架构文档
├── build.zig                          # Zig 0.16 原生构建与依赖配置
├── build.zig.zon                      # Zig 依赖声明 (zlcore, zlquic)
├── zlbench.toml                       # 统一声明式压测配置
├── zlbench.toml.example               # 配置模板
├── zig-out/bin/zlbench               # zig build 生成的可执行文件
│
├── src/                               # 纯 Zig 原生平台代码库 (零外部脚本/零 Python)
│   ├── main.zig                       # 命令行主入口
│   ├── cli.zig                        # 统一参数解析与所有场景子命令分发
│   ├── signals.zig                    # SIGINT/SIGTERM 原子置位，场景循环在 tick 点收尾出部分报表
│   ├── config/                        # 纯 Zig TOML 解析与配置校验
│   │   └── toml.zig
│   ├── engine/                        # 纯 Zig 原生零拷贝/事件驱动多协议引擎
│   │   ├── http1.zig                  # HTTP/1.1 连接池与 Pipeline
│   │   ├── http2.zig                  # HTTP/2 多路复用流引擎
│   │   ├── http3.zig                  # HTTP/3 QUIC 原生引擎
│   │   ├── websocket.zig              # WebSocket RFC 6455 非阻塞 epoll 双向流引擎
│   │   ├── grpc.zig                   # gRPC 5字节 Envelope 编码与 Protobuf 引擎
│   │   └── runner.zig                 # 统一执行抽象与多协议路由分发
│   ├── proto/                         # 协议状态机与编解码
│   │   ├── address.zig                # IPv4 / IPv6 原生双栈解析器 (支持 [::1] 语法)
│   │   ├── websocket_frame.zig        # RFC 6455 掩码、帧编解码与 SHA1 握手计算
│   │   ├── protobuf.zig               # 纯 Zig Protobuf 编解码与 gRPC 帧序列化
│   │   ├── hpack.zig                  # HTTP/2 HPACK 动态表与霍夫曼编解码
│   │   ├── qpack.zig                  # HTTP/3 QPACK 静态/动态指令解析
│   │   ├── quic_client_tls.zig        # QUIC 客户端 TLS 1.3 握手
│   │   └── http_request.zig           # 控制面请求读取：分片收齐 + 上限显式 413
│   ├── scenarios/                     # 纯 Zig 原生全场景编排
│   │   ├── template.zig               # 动态模板变量生成 (UUID v4, 时间戳, 计数器)
│   │   ├── transaction.zig            # 会话级多步上下文事务解析器与串联模拟 (Roadmap 原型)
│   │   ├── blast.zig                  # 极速压测
│   │   ├── ladder.zig                 # 自动化并发阶梯扫描与加权 SLA 门禁
│   │   ├── soak.zig                   # 长期稳定性与周期采样
│   │   ├── baseline.zig               # 基线捕获与历史回归对比
│   │   ├── adaptive.zig               # 动态自适应拐点探测与安全熔断
│   │   ├── capacity.zig               # C10k~C100k+ 连接容量分级验证
│   │   └── chaos.zig                  # RST 暴毙与空闲突发混沌注入
│   ├── agent/                         # 超大规模 Enterprise Daemon Agent (v1.0.0)
│   │   └── agent.zig                  # 常驻轻量 Agent (监听 9091，提供高效 RPC 控制面；多任务槽并发可配)
│   ├── orchestrator/                  # 纯 Zig 跨节点集群协同
│   │   ├── cluster.zig                # 节点发现、SSH 自动部署、6-IP 分布式发流
│   │   ├── remote_exec.zig            # ssh/scp 引号唯一来源与远端失败诊断（stderr/exit 码回传）
│   │   └── agent_cluster.zig          # 500+ 发压机 T0 纳秒屏障广播调度与指标流式聚合
│   ├── doctor/                        # 纯 Zig 环境与硬件诊断
│   │   └── doctor.zig                 # NUMA、大页、NIC 队列与系统调优自动化检查
│   ├── report/                        # 纯 Zig 商业级多维报表引擎
│   │   ├── html.zig                   # 暗黑玻璃拟态 SVG 交互报告 (零外部 CDN 依赖)
│   │   ├── markdown.zig               # 面向 CI/CD PR 评审的摘要表格
│   │   ├── prometheus.zig             # Prometheus / OpenMetrics 指标暴露（含 hdr 直方图桶 _bucket/_sum/_count）
│   │   ├── timeseries.zig             # 区间时序落盘（CSV/JSONL：qps/p50/p99/rss/fds/cpu）
│   │   ├── grafana.zig                # Grafana Dashboard 模板生成
│   │   └── terminal.zig               # ANSI 彩色终端输出
│   ├── stats/                         # 纯 Zig 高精度时延与吞吐度量
│   │   ├── histogram.zig              # HDR 高动态范围直方图
│   │   ├── metrics.zig                # P50/P90/P99 百分位、窗口 QPS 与直方图快照（区间分位）
│   │   ├── environ.zig                # 环境元数据 + run_id（git sha/CPU/内核/sysctl/随机种子）
│   │   ├── procsample.zig             # /proc 采样（RSS/fd/CPU tick/softnet drop/RetransSegs）
│   │   └── saturation.zig             # 客户端饱和判定（CPU 连续超阈/drop/重传/fd 上限）
│   ├── security/                      # 控制面安全护栏
│   │   └── guard.zig                  # 回环默认判定、常量时间令牌比较、目标白名单与元数据地址拦截
│   └── webui/                         # 纯 Zig 嵌入式 Web 控制台与 CI/CD API（按层拆分，依赖只能自下而上）
│       ├── webui.zig                  # façade：只持有 startServer（监听/accept/线程派发）
│       ├── routes.zig                 # HTTP 路由与端点（REST API、导出、阻塞式压测、WS）
│       ├── jobs.zig                   # 任务状态机：内存面板 + 落盘恢复 + 请求体解析
│       ├── http_util.zig              # 收分片/鉴权/响应封装/静态资源装载
│       ├── futex.zig                  # 跨线程 futex 互斥量（最底层，无向上依赖）
│       ├── job_store.zig              # 任务队列落盘（append-only 事件流 + 按 job_id 归并回放）
│       └── static.zig                 # 嵌入式暗黑玻璃拟态 SPA
│
├── scripts/                           # 纯测试用途 CI 门禁（不参与产品运行时）
│   ├── test_cli_gate.py               # CLI/JSON 正确性 fail-closed 门禁（本地回环 fixture）
│   ├── test_integration.sh            # HTTP/2 端到端硬性门禁 (nginx TLS)；HTTP/3 实验性、不纳入门禁
│   ├── test_h1_keepalive_close.sh     # HTTP/1.1 服务端收链回归（nginx keepalive_requests 多档，拦 Connection: close 不识别复发）
│   ├── test_release_smoke.sh          # Release 冒烟门禁（ReleaseFast 独立 prefix + CLI/JSON 复跑，不覆盖 Debug 产物）
│   ├── test_controlplane_security.sh  # 控制面安全门禁（绑定/令牌/目标/systemd/任务落盘/webui 分层护栏）
│   ├── test_exporters.sh            # 导出器解析门禁（--csv/--junit/--prom 经真实解析器回环，抓自由文本未转义导致的 Jenkins/GitLab/Prometheus 下游解析失败）
│   ├── install_zlbench_units.sh       # 安装 zlbench-ui/zlbench-agent 的 systemd 单元（env 0600 fail-closed）
│   ├── systemd/                       # zlbench-{ui,agent}.service 单元与 *.env.example 参数模板
│   ├── h3_interop_smoke.sh            # H3 跟第三方服务端（aioquic）的互操作冒烟（非门禁）
│   └── h3_aioquic_server.py           # 上述冒烟用的 aioquic HTTP/3 服务端（逐条打印解出的请求头）
│
├── ci/                                # 跨项目 CI/CD 自动化流水线集成
│   ├── curl_perf_gate.sh              # 便携式门禁脚本 (Fail-Closed)
│   ├── github-action-perf-gate.yml    # GitHub Actions 自动化门禁模板
│   └── gitlab-ci-perf-gate.yml        # GitLab CI 自动化门禁模板
│
├── plugins/                           # 外部被测服务 (SUT) 调优与接入指南
│   ├── nginx/README.md
│   ├── envoy/README.md
│   ├── generic_http/README.md
│   └── zlstack/README.md
│
└── docs/                              # 系统架构与使用指南
```

---

## 核心能力矩阵

| 能力维度 | 特性与设计 | 优势说明 |
|:---|:---|:---|
| **纯 Native 架构** | 100% 纯 Zig 0.16 零分配事件驱动模型 | 单文件自包含可执行（静态链接 OpenSSL），运行期无 Python 环境要求、无 wrk/h2load 依赖、无外部 Shell 胶水 |
| **全协议栈原生支持** | HTTP/1.1、HTTP/2、**HTTP/3 (QUIC) [实验性]**、**WebSocket (RFC 6455)**、**gRPC (真实 HTTP/2 帧层 + 5 字节 Envelope + Protobuf)** | 原生零拷贝帧编解码与多路复用；H1/H2 端到端已由 nginx 集成门禁验证。**HTTP/3 为实验性能力**：手写 QPACK（静态表）客户端已在受限范围内与第三方实现（aioquic/pylsqpack）完成互操作冒烟（`scripts/h3_interop_smoke.sh`，不纳入硬门禁），能力面主张仅限该脚本范围，见「已知限制」 |
| **IPv4 / IPv6 原生双栈** | `address.zig` 支持 `[::1]` 语法、`AF_INET6` 原生套接字、DNS 双栈解析 | 支持 `-6`/`--ipv6` 或 `-4`/`--ipv4` 强制协议栈偏好 |
| **有状态会话事务链（原型）** | 动态模板引擎（UUID v4、递增计数器、毫秒时间戳）+ 上下文变量提取 | **[EXPERIMENTAL]** 步骤解析与 JSON 字段提取已在 `scenarios/transaction.zig` 就绪，但**多步串联尚未接入执行引擎**：`zlbench transaction` 当前等价于单请求 `run`，传入 `{"steps":...}` 会被 fail-closed 拒绝（退出码 2），不会把单请求指标冒充事务链指标 |
| **超大规模 Agent 模式** | `agent.zig` 轻量 Daemon Agent + T0 纳秒发射屏障对齐 | 彻底消除跨网络 SSH 启动抖动，支持 500+ 发压机分布式毫秒级微秒级齐发 |
| **自适应拐点探测** | `adaptive` 闭环引擎，AIMD 加压逼近 Knee-Point 与 70% 安全容量 | SLA 悬崖毫秒级主动熔断保护，杜绝打崩被测生产集群 |
| **商业级报表生态** | 原生内嵌暗色玻璃拟态 HTML 报表、OpenMetrics、Grafana JSON、Markdown | **零网络/零 CDN 依赖**，内嵌原生交互式 SVG 延迟 CDF 曲线 |
| **WebUI 实时大屏** | 单二进制直接内置 HTTP 服务与 60FPS Canvas 实时波形 | 支持在线下发压测、终止、指标监控与实时日志追溯 |
| **CI/CD 自动化门禁** | 同步阻塞 API (`POST /api/v1/benchmark`) 与异步作业队列 (`/api/v1/jobs`) | SLA 达标返回 200，SLA 违规返回 412 (Fail-Closed，阻断 PR 构建)。设置 `ZLBENCH_API_TOKEN` 后所有 `POST /api/*` 需 `Authorization: Bearer <token>`（常量时间比较）；**默认只监听 `127.0.0.1`**，绑定非回环地址却未设置令牌时**拒绝启动（退出码 2）**，不再是"告警后裸奔" |

---

WebUI 的同步和异步入口接受相同的任务参数。支持吞吐压测 `scenario: "blast"` 和持续压测 `scenario: "soak"`。持续压测入口可从 `GET /api/scenarios` 载入 TOML 中的时长、并发和 SLA。长稳报告按 `[soak]` 的 `interval_s` 汇集各发压端的连续采样，显示区间 QPS、请求错误率、RSS、FD 数和首次超限。分布式长稳只用所有选定端点的对齐区间判定集群 `min_qps`。可在 `[soak]` 中配置 `endpoint_min_qps` 单独检查各端点，默认 0 表示关闭。错误率和 `max_rss_growth_pct` 继续逐端点检查。历史页和 `GET /api/v1/jobs/<id>/soak` 保留最近 128 个明细点，并为每个端点保留最多 32 个覆盖全程采样的趋势桶，记录最低区间 QPS 和资源峰值。

长稳 `soak_verdict` 为 `PASS`、`FAIL` 或 `INCOMPLETE`。`overall_sla_pass` 保留整轮 SLA 判定。同步接口仅在整轮 SLA 和长稳判定都通过时返回 HTTP 200，长稳失败或证据不足返回 HTTP 412。HTML 和 Markdown 导出也显示长稳判定、整轮 SLA 和超限或缺样证据。新版本 Agent 可按游标补拉错过的区间，任务完成时会先取回终态尾段再判定。Agent 按任务保留采样，`ZLBENCH_AGENT_SAMPLE_MAX_BYTES` 默认 64 MiB，`ZLBENCH_AGENT_SAMPLE_TTL_SECONDS` 默认 3600 秒。任务结束后达到保留期或任务槽被复用时释放采样。触及容量上限或保留期时，Agent 返回缺样原因。

可通过 `proto` 选择协议，通过 `verify_tls`、`prefer_ipv6` 和 `dns_resolver` 配置传输与解析。分布式任务使用启动 WebUI 时加载的 TOML 配置和请求中的 `nodes` 筛选。同步任务的样本无效或 SLA 未达标时返回 412。同步响应和异步任务详情都包含 `sample_valid` 与 `validity_reason`。

历史页支持按发压端点筛选，实时和历史端点报告均可按列排序。历史对比展示已保存的发压端点、传输和 SLA 配置。新任务重启后可从历史页查看配置并提交复跑。`POST /api/v1/jobs/<id>/rerun` 复用现有鉴权、目标检查和分布式预检，并分配新任务 ID。历史配置缺失或分布式端点、顺序及传输设置变化时返回 409。

使用 `POST /api/stop?job_id=<id>` 取消指定的活动任务。接口接受取消后，任务在收尾结束时转为 `CANCELLED`。活动任务 ID 可从 `GET /api/status` 获取。

## 快速上手

### 1. 编译
```bash
# 调试编译
zig build

# 高性能发布构建 (极力推荐)
zig build -Doptimize=ReleaseFast

# 验证测试（全量单元/集成，当前 148 个）
zig build test --summary all
```

### 2. 常用命令速查

```bash
# 1. 基础极速压测
./zig-out/bin/zlbench http://192.168.2.148:8080/

# 2. 分布式 6-IP 协同发压 (6000 并发)
./zig-out/bin/zlbench run -D -c 6000 http://192.168.2.148:8080/
#    加 --json 时，除聚合字段外还输出 "nodes" 数组：每个 endpoint 一行
#    {host, bind_ip, conns, success, qps, p99_ms, requests_sent/completed/failed,
#     status_2xx, errors_connect/timeout/read_write, error_msg}，
#    各节点计数之和与聚合值守恒，供 CI 定位劣化节点（单机 run --json 不含该字段）。

# 3. 自动化并发阶梯扫描与 SLA 门禁 (5k, 10k, 20k)
#    每档默认 repeat=3，输出 mean ± 95%CI，相邻档 CI 重叠时判定为噪声平台（不谎报拐点）
./zig-out/bin/zlbench ladder -D -g 5000,10000,20000 http://192.168.2.148:8080/

# 3b. 单机压测并导出区间时序（每秒 QPS/P50/P99/RSS/fd/CPU），供画图或对账
./zig-out/bin/zlbench run -c 512 -d 60s --timeseries run.csv http://192.168.2.148:8080/

# 4. 动态自适应容量拐点发现与安全熔断
./zig-out/bin/zlbench adaptive -D --max-conns 50000 http://192.168.2.148:8080/

# 5. C10k~C100k+ 连接容量与保活分级验证
./zig-out/bin/zlbench capacity -D -c 10000 http://192.168.2.148:8080/

# 6. 集群状态探测与一键部署
./zig-out/bin/zlbench cluster status
./zig-out/bin/zlbench cluster deploy

# 7. 全节点硬件与内核环境体检
./zig-out/bin/zlbench doctor -D

# 8. 启动 WebUI 实时控制台与 CI/CD API (默认端口 8091)
#    默认只监听回环 127.0.0.1 —— 无令牌时不可能把压测执行器暴露到网络。
#    跨机/CI 访问：先 export ZLBENCH_API_TOKEN=<token>，再显式 --host <内网IP>。
./zig-out/bin/zlbench ui --port 8091
#    跨机（必须带令牌，否则直接拒绝启动）：
#    ZLBENCH_API_TOKEN=<token> ./zig-out/bin/zlbench ui --port 8091 --host 0.0.0.0

# 9. HTTP/3 基线固化（QUIC-02）：固定 H3 负载 → 保存原始 JSON → 生成回归基线
#    默认 1000 连接 × 10 streams × 60s；输出到 <repo>/benchmarks/h3/
../scripts/capture_h3_baseline.sh https://192.168.2.148:8443/
#    可用 H3_CONNECTIONS / H3_STREAMS / H3_DURATION / H3_WARMUP 覆盖；
#    H3_BASELINE_CHECK=1 时同时用刚生成的基线做 fail-closed 回归门禁。
```

---

## 跨项目 CI/CD 自动化性能门禁集成

任何外部项目（Nginx、Envoy、Go/Rust/Java/Python 微服务）均可在其构建流程中调用 ZLBench 进行性能回归验证：

### 1. 便携式 cURL 门禁脚本 (`ci/curl_perf_gate.sh`)
```bash
# 语法: bash ci/curl_perf_gate.sh <项目名> <目标URL> <并发数> <持续时间s> <P99延迟上限ms>
ZLBENCH_HOST="http://192.168.2.149:8091" bash ci/curl_perf_gate.sh \
  payment-service http://192.168.2.148:8080/pay 2000 10 20
```
> **Fail-Closed 保证**：若 P99 > 20ms 或 QPS 不达标，ZLBench 返回 `HTTP 412`，脚本自动退出并返回状态码 `2`，中断流水线。

### 2. GitHub Actions 工作流模板 (`ci/github-action-perf-gate.yml`)
在任何项目中创建 `.github/workflows/perf-gate.yml`：
```yaml
name: Performance SLA Gate
on: [pull_request]

jobs:
  zlbench-gate:
    runs-on: ubuntu-latest
    steps:
      - name: Trigger ZLBench Performance Gate
        run: |
          RESP=$(curl -s -w "\n%{http_code}" -X POST http://192.168.2.149:8091/api/v1/benchmark \
            -H "Content-Type: application/json" \
            -d '{
              "project": "${{ github.repository }}",
              "url": "http://192.168.2.148:8080/",
              "concurrency": 2000,
              "duration_s": 10,
              "sla_p99_ms": 20
            }')
          HTTP_CODE=$(echo "$RESP" | tail -n1)
          if [ "$HTTP_CODE" -ne 200 ]; then
            echo "❌ Performance SLA Gate Failed (HTTP $HTTP_CODE)"
            exit 1
          fi
          echo "✅ Performance SLA Gate Passed!"
```

### 3. GitLab CI 模板 (`ci/gitlab-ci-perf-gate.yml`)
```yaml
performance-gate:
  stage: test
  image: curlimages/curl:latest
  script:
    - |
      curl -f -s -X POST http://192.168.2.149:8091/api/v1/benchmark \
        -H "Content-Type: application/json" \
        -d '{
          "project": "'"$CI_PROJECT_NAME"'",
          "url": "http://192.168.2.148:8080/",
          "concurrency": 1000,
          "duration_s": 10,
          "sla_p99_ms": 20
        }'
```

---

## 长驻部署（systemd）

发压机上的 agent 与控制机上的 ui 属于长驻进程，交给 systemd 管生命周期，日志统一交接给 journald：

```bash
# 控制机（网关 + 控制台）与发压机（只装 agent）分别按需安装
sudo bash scripts/install_zlbench_units.sh --component both        # 控制机
sudo bash scripts/install_zlbench_units.sh --component agent --no-start   # 发压机
```

- **参数只能落在 env 文件**：`/etc/zlbench/zlbench-{ui,agent}.env`（安装器从 `scripts/systemd/*.env.example`
  生成，权限强制 0600；已存在但权限过宽时安装**直接失败退出**，因为里面会有 token）。
  单元里 `Environment=` 给默认值、`EnvironmentFile=` 紧随其后用于覆盖，`ExecStart` 上**不出现任何密钥**
  （命令行会被 `ps` / `systemctl show` 读到）。
- **默认回环**：单元默认 `127.0.0.1`。要跨机互联必须显式改 `ZLBENCH_AGENT_HOST` **并**配
  `ZLBENCH_API_TOKEN`，否则进程自身 fail-closed 起不来 —— 这条策略只在代码里实现一次，单元不复制它。
- **状态可持久**：`StateDirectory` + `WorkingDirectory=/var/lib/zlbench-{ui,agent}`，报表与
  任务历史（`ZLBENCH_JOB_STORE`）落在状态目录，重启不丢；单元带 `ProtectSystem=full`/`PrivateTmp`/
  `NoNewPrivileges`，实测在此硬化环境内 agent 仍能正常派生 engine 子进程出指标。
- **停机语义**：`KillSignal=SIGTERM` + `TimeoutStopSec=30`。agent 收到信号后不是立刻退，而是给每个
  在跑任务槽打停止标记并有界排空（≤5s），线程在 tick 点落终态、输出部分报表；日志会写明
  `已通知 N 个在跑任务收尾（未排空 M 个）`，M>0 就是真丢了数据，别当成正常退出。
- **看日志 / 排障**：`journalctl -u zlbench-agent -f`、`systemctl status zlbench-agent`；
  改参数用 `systemctl edit` 生成 drop-in 或编辑 env 文件后 `systemctl restart`。
- **二进制位置**：单元写死 `/usr/local/bin/zlbench`（与 `cluster deploy` 下发的实体文件一致）。
  用 `ProtectHome=true` 的服务去跑一个指回 `/root` 的软链接会被判 `203/EXEC`，安装器因此优先复用
  已存在的 `/usr/local/bin/zlbench`，只在缺失时才从 `--bin` 拷贝。

---

## 选择分布式发压端

在 WebUI 打开分布式模式后，可逐个选择源 IP、选择某台主机的全部源 IP，或选择本机用户态节点。总并发按选中端点分配，至少每个端点一条连接。同一 Agent 同时运行多个源 IP 时，`--max-tasks` 需覆盖选中的端点数。

API 的 `nodes` 和 CLI 的 `--nodes` 均接受 `local`、主机名和 `endpoint:<主机>@<源IP>`。主机名选中该主机的全部已配置端点，精确 ID 可从 `GET /api/cluster/nodes` 获取。

WebUI 的手动预检与同步、异步 API 提交共用检查逻辑。提交分布式任务时，控制台会重新检查所选端点。明显失败时返回 HTTP 409 和逐端点原因，不创建任务。预检整体等待预算为 5 秒，由最多 8 个全局后台线程并行检查。旧 Agent 未提供绑址或容量信息时显示「未验证」，实际任务槽仍由 Agent 派发时核定。

SSH 发压端在 `zlbench version --json` 声明 `ssh_live_telemetry: 1` 时上报运行阶段、区间指标和延迟直方图。未声明该能力的版本继续返回最终报告。SSH 子进程继承控制台的环境，支持通过 `SSH_AUTH_SOCK` 使用已加载的密钥。

控制台用 SSH 版本探测和 Agent 状态响应中的墙钟时间估计偏差区间。SSH 发压任务在同一会话里每 3 秒复测，计时从会话就绪后开始。端点表显示时钟已验证、超限或证据不足。发压端之间或相对控制端的偏差区间能确认超过 150ms 时，暂停集群实时汇总，并显示偏差范围。即使偏差后来恢复，该轮完成时仍会按 `generator_clock_skew` 标记样本无效，最终 SLA 判失败。端点实时采样与任务终态报告仍可用。检测到控制端墙钟跳变时丢弃本次探测。偏差证据不足时，现有测量窗口校验继续生效。

## 安全姿态与已知限制

诚实标注当前实现边界，避免能力被误读：

- **TLS 证书校验（默认关闭，opt-in）**：压测常针对自签名测试端点，默认不校验证书。
  对 `https`/`wss`/`grpcs` 目标传入 `--verify-tls` 即启用**证书链校验 + 系统根证书 + 主机名匹配**；
  未启用时运行前会打印明确告警。HTTP/3 同样支持 `--verify-tls`；实验性 ML-DSA-65 证书
  （自签、叶+CA 或中间 CA 链）需额外传 `--ca-file <pem>`（叶证书或 CA 证书）与 `--allow-mldsa`，
  若服务端下发 OCSP staple 会一并校验；`--crl-file <pem>` 可启用 CRL 吊销检查，
  否则按策略拒绝。
- **控制面绑定口径（默认回环 + fail-closed）**：`zlbench ui` 与 `zlbench agent` **默认只监听
  `127.0.0.1`**。显式 `--host` 绑定非回环地址却未设置 `ZLBENCH_API_TOKEN` 时，**启动即拒绝
  （退出码 2）** 并打印补偿动作 —— 把一台能对外发压的机器裸露给整个网络，代价远高于一次启动失败。
  `--host` 同时作用于 ui 与 agent。
- **Agent 并发任务数可配**：`zlbench agent --max-tasks <N>`（或 `ZLBENCH_AGENT_MAX_TASKS`，默认 1，上限 16）
  允许单个 agent 进程同时承载 N 个压测任务，每个任务占一个独立任务槽，互不覆盖指标。
  额度用满时 `task/dispatch` 返回 **429**（带 `busy_tasks`/`max_tasks`，不排队、不假装接受）。
  派发响应带 `task_id`，`task/status?task=<id>` 与 `task/stop?task=<id>` 可精确寻址；
  **不带 id 的 status 仍读"最近一次分配的槽"**，旧编排侧契约不变（`max_tasks=1` 时与单槽实现完全等价）。
- **CI/CD REST API 鉴权**：设置 `ZLBENCH_API_TOKEN` 后，所有写操作端点要求
  `Authorization: Bearer <token>`（或 `X-API-Token`），比较为**常量时间**（`security/guard.zig::tokenEquals`），
  避免逐字节爆破的时序侧信道；未配置令牌时仅回环可达。
- **压测目标白名单（SSRF 防护）**：`ZLBENCH_TARGET_ALLOWLIST`（逗号分隔，支持 `host`、`host:port`、
  `10.*` 前缀通配、`*`）收敛可派发目标；无论白名单如何配置，**云元数据与链路本地地址
  （`169.254.0.0/16`、`fe80::/10`、`metadata.google.internal` 等）永远拒绝**。UI 与 Agent 的
  派发路径都过同一道校验，拒绝原因原样回传（`target rejected: ...`），CI 日志可直接定位配置错误。
  该门禁由 `scripts/test_controlplane_security.sh` 覆盖（fail-closed；断言清单以脚本输出为准，不在文档里写死条数）。
- **分布式编排命令注入防护**：`cluster` _ssh/scp_ 下发前对目标 URL 做白名单校验
  (`isSafeUrlForShell`)，拒绝含 shell 元字符的输入，fail-closed 阻断注入。
- **IPv6 双栈**：全引擎（H1/H2/H3/WebSocket/gRPC + capacity/chaos）已统一
  `sockaddr_storage` + 真实 `socklen_t`，支持 `[::1]` 字面量与 DNS 双栈解析、`-6`/`-4` 偏好。
- **HTTP/3 = 实验性（不纳入硬门禁）**：HTTP/3 客户端使用手写 QPACK（仅静态表，无动态表更新）。
  已用 `scripts/h3_interop_smoke.sh` + aioquic（内部为 pylsqpack 严格解码器）做互操作冒烟：
  静态表编码的请求 HEADERS 可被对端完整解出（4 个伪头逐字正确），双向零失败、零超时。
  但这只证明**本冒烟覆盖的方向**（单响应形态、本机回环、不校验证书），不证明 H3 协议栈的
  整体 RFC 符合度：动态表、trailers、push、DATAGRAM、连接迁移等能力面未实现也未验证，
  因此 H3 仍不纳入硬门禁（单次冒烟不足以拦住稳定回归）。生产关键路径请选用 H1/H2。
- **分布式加权聚合口径**：多 Agent 指标聚合为各节点窗口内 QPS/分位数的加权合并，
  为近似估计（非全局精确重算），已在 `cluster.zig` 源码注释明示。

---

## 测量严谨性（可复现 / 可判定）

压测结论只有在"环境可复现、噪声可量化、天花板可识别"时才成立，ZLBench 把这三件事写进产物而不是文档里：

| 能力 | 实现 | 为什么必须有 |
|:---|:---|:---|
| **run_id 与环境元数据** | `stats/environ.zig`：git sha（build 期注入，支持 `-Dgit-sha=`）、CPU 型号/核数、内核版本、关键 sysctl、随机种子 | "升级后 P99 变差"能直接定位到具体提交与机器差异，而不是靠回忆 |
| **区间时序导出** | `--timeseries <file.csv\|.jsonl>`：每秒一行 `qps/requests/errors/bytes/p50/p99/rss_kb/fds/cpu_pct` | 只有一个总平均值会掩盖抖动（前半段 60k、后半段 20k 的平均值看起来还行）；HTML 报表同时绘制吞吐与区间 P99 折线 |
| **区间分位（非累积分位）** | `metrics.HistogramSnapshot`（3 槽轮转 + seq 校验）逐 worker 发布直方图快照，相邻快照做逐桶饱和相减；首个区间以空基线计算 | 累积分位会把前 10 秒的坏数据永久稀释进后面每一行，失去"何时开始劣化"的信息 |
| **客户端饱和检测** | `stats/saturation.zig`：CPU 连续 2 个区间 ≥98%×核数、softnet drop ≥1000/s、TCP 重传 ≥0.5%、fd ≥95% rlimit 任一 critical | 先撞墙的往往是发压机自己。发压机饱和时测得的是"压机天花板"，因此直接推翻该样例有效性（`valid=false` + `validity_reason=client_*_saturated`），而不是给个漂亮数字 |
| **重复与置信区间** | `ladder` 默认 `repeat=3`，小样本用 t 分布（n=2→12.706, n=3→4.303, …）算 `mean ± 95%CI`；相邻档判定为 `improvement / plateau / regression / undetermined` | 单次测量无法区分"真的提升 3%"和"跑动噪声"。判定顺序：CI 分离 → 方向；否则相对增益 ≥5% → improvement，≤-5% → regression，其余 → plateau；**CI 半宽 >25% 均值时一律 `undetermined`/`inconclusive`**（n=2 时 78% 的增长也判不了，绝不硬报拐点） |
| **Prometheus 直方图** | `report --prom` 输出 `zlbench_latency_ms_bucket{le=...}` / `_sum` / `_count`（累积桶） | 只有分位数标量时无法在 Prometheus 侧做跨实例聚合，也无法用 `histogram_quantile()` 复核 |

> 口径边界：分布式模式各节点只做本地区间采样，`--timeseries` 与客户端饱和检测在分布式下自动跳过并告警
> （宁缺毋滥，不输出假曲线/假判定）；分布式聚合分位为加权近似，见「已知限制」。

---

## 报表与监控生态直出

压测完成后可一键生成多模态报表：
- **独立 HTML 报表**：`./zig-out/bin/zlbench report result.json --html report.html`
- **Prometheus 指标**：`./zig-out/bin/zlbench report result.json --prom metrics.prom`
- **CI/CD PR 摘要**：`./zig-out/bin/zlbench report result.json --md summary.md`
- **Grafana 大屏**：`./zig-out/bin/zlbench report --grafana-dashboard > dashboard.json`
