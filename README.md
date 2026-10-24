# ZLBench: 商业级全协议原生高并发压测与自动化质量门禁平台

`zlbench` 是纯 **Zig 0.16** 原生开发的高性能商业级全协议压测与容量质量门禁引擎。**彻底剔除所有外部 Python 与 Shell 脚本依赖**，以单个独立编译、零依赖的高性能二进制，提供对标 `wrk`（HTTP/1.1）与 `h2load`（HTTP/2）的极速压测能力，并内建分布式集群调度、自适应闭环拐点探测、现代可视化大屏与面向外部项目 CI/CD 流程的自动化门禁 REST API。

> **口径说明**：`zlbench` **运行时二进制零外部脚本依赖**；仓库另在 `scripts/` 下提供纯测试用途的 CI 门禁（`test_cli_gate.py`、`test_integration.sh`、`test_h1_keepalive_close.sh`）与一个 HTTP/3 第三方互操作冒烟（`h3_interop_smoke.sh` + `h3_aioquic_server.py`，需 Python 依赖、不入门禁），以及 `ci/` 下的跨项目流水线集成模板，这些**不参与产品运行时**。

---

## 平台架构全景

```
zlbench/
├── README.md                          # 产品级商业平台架构文档
├── build.zig                          # Zig 0.16 原生构建与依赖配置
├── build.zig.zon                      # Zig 依赖声明 (zlcore, zlquic)
├── zlbench.toml                       # 统一声明式压测配置
├── zlbench.toml.example               # 配置模板
├── zlbench -> zig-out/bin/zlbench     # 原生二进制快捷入口 (单文件自包含可执行)
│
├── src/                               # 纯 Zig 原生平台代码库 (零外部脚本/零 Python)
│   ├── main.zig                       # 命令行主入口
│   ├── cli.zig                        # 统一参数解析与所有场景子命令分发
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
│   │   └── quic_client_tls.zig        # QUIC 客户端 TLS 1.3 握手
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
│   │   └── agent.zig                  # 常驻轻量 Agent (监听 9091，提供高效 RPC 控制面)
│   ├── orchestrator/                  # 纯 Zig 跨节点集群协同
│   │   ├── cluster.zig                # 节点发现、SSH 自动部署、6-IP 分布式发流
│   │   └── agent_cluster.zig          # 500+ 发压机 T0 纳秒屏障广播调度与指标流式聚合
│   ├── doctor/                        # 纯 Zig 环境与硬件诊断
│   │   └── doctor.zig                 # NUMA、大页、NIC 队列与系统调优自动化检查
│   ├── report/                        # 纯 Zig 商业级多维报表引擎
│   │   ├── html.zig                   # 暗黑玻璃拟态 SVG 交互报告 (零外部 CDN 依赖)
│   │   ├── markdown.zig               # 面向 CI/CD PR 评审的摘要表格
│   │   ├── prometheus.zig             # Prometheus / OpenMetrics 指标暴露
│   │   ├── grafana.zig                # Grafana Dashboard 模板生成
│   │   └── terminal.zig               # ANSI 彩色终端输出
│   ├── stats/                         # 纯 Zig 高精度时延与吞吐度量
│   │   ├── histogram.zig              # HDR 高动态范围直方图
│   │   └── metrics.zig                # P50/P90/P99 百分位与窗口 QPS 汇聚
│   └── webui/                         # 纯 Zig 嵌入式 Web 控制台与 CI/CD API
│       ├── webui.zig                  # POSIX 非阻塞 HTTP 服务器与 REST API
│       └── static.zig                 # 嵌入式暗黑玻璃拟态 SPA
│
├── scripts/                           # 纯测试用途 CI 门禁（不参与产品运行时）
│   ├── test_cli_gate.py               # CLI/JSON 正确性 fail-closed 门禁（本地回环 fixture）
│   ├── test_integration.sh            # HTTP/2 端到端硬性门禁 (nginx TLS)；HTTP/3 实验性、不纳入门禁
│   ├── test_h1_keepalive_close.sh     # HTTP/1.1 服务端收链回归（nginx keepalive_requests 多档，拦 Connection: close 不识别复发）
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
| **有状态会话事务链** | 动态模板引擎（UUID v4、递增计数器、毫秒时间戳）+ 上下文变量提取 | 支持多步事务链（登录 $\to$ 提取 Token $\to$ 加购 $\to$ 结算）高保真业务仿真 |
| **超大规模 Agent 模式** | `agent.zig` 轻量 Daemon Agent + T0 纳秒发射屏障对齐 | 彻底消除跨网络 SSH 启动抖动，支持 500+ 发压机分布式毫秒级微秒级齐发 |
| **自适应拐点探测** | `adaptive` 闭环引擎，AIMD 加压逼近 Knee-Point 与 70% 安全容量 | SLA 悬崖毫秒级主动熔断保护，杜绝打崩被测生产集群 |
| **商业级报表生态** | 原生内嵌暗色玻璃拟态 HTML 报表、OpenMetrics、Grafana JSON、Markdown | **零网络/零 CDN 依赖**，内嵌原生交互式 SVG 延迟 CDF 曲线 |
| **WebUI 实时大屏** | 单二进制直接内置 HTTP 服务与 60FPS Canvas 实时波形 | 支持在线下发压测、终止、指标监控与实时日志追溯 |
| **CI/CD 自动化门禁** | 同步阻塞 API (`POST /api/v1/benchmark`) 与异步作业队列 (`/api/v1/jobs`) | SLA 达标返回 200，SLA 违规返回 412 (Fail-Closed，阻断 PR 构建)。设置 `ZLBENCH_API_TOKEN` 后所有 `POST /api/*` 需 `Authorization: Bearer <token>`；未设置则启动显著告警且 API 完全开放（仅限可信内网） |

---

## 快速上手

### 1. 编译
```bash
# 调试编译
zig build

# 高性能发布构建 (极力推荐)
zig build -Doptimize=ReleaseFast

# 验证测试 (81/81 全量单元/集成测试)
zig build test
```

### 2. 常用命令速查

```bash
# 1. 基础极速压测
./zlbench http://192.168.2.148:8080/

# 2. 分布式 6-IP 协同发压 (6000 并发)
./zlbench run -D -c 6000 http://192.168.2.148:8080/

# 3. 自动化并发阶梯扫描与 SLA 门禁 (5k, 10k, 20k)
./zlbench ladder -D -g 5000,10000,20000 http://192.168.2.148:8080/

# 4. 动态自适应容量拐点发现与安全熔断
./zlbench adaptive -D --max-conns 50000 http://192.168.2.148:8080/

# 5. C10k~C100k+ 连接容量与保活分级验证
./zlbench capacity -D -c 10000 http://192.168.2.148:8080/

# 6. 集群状态探测与一键部署
./zlbench cluster status
./zlbench cluster deploy

# 7. 全节点硬件与内核环境体检
./zlbench doctor -D

# 8. 启动 WebUI 实时控制台与 CI/CD API (默认端口 8091)
#    默认监听全部接口 (0.0.0.0/:: 双栈)，启动横幅会打印真实绑定地址并告警；
#    仅本机使用请加 --host 127.0.0.1，跨机/CI 访问务必设置 ZLBENCH_API_TOKEN 并配置防火墙。
./zlbench ui --port 8091
#    仅本机：./zlbench ui --port 8091 --host 127.0.0.1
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

## 安全姿态与已知限制

诚实标注当前实现边界，避免能力被误读：

- **TLS 证书校验（默认关闭，opt-in）**：压测常针对自签名测试端点，默认 `SSL_VERIFY_NONE`。
  对 `https`/`wss`/`grpcs` 目标传入 `--verify-tls` 即启用**证书链校验 + 系统根证书 + 主机名匹配**；
  未启用时运行前会打印明确告警。**HTTP/3 例外**：H3 走手写 TLS（仅密钥派生 + Finished 校验），
  不具备任何证书校验能力，因此 `--h3 --verify-tls` 被 fail-closed 拒绝，而不是被静默忽略。
- **CI/CD REST API 鉴权**：设置环境变量 `ZLBENCH_API_TOKEN` 后，所有写操作端点要求
  `Authorization: Bearer <token>`（或 `X-API-Token`）精确匹配；未配置令牌时 API 无鉴权，
  仅应在可信内网/本地运行（启动横幅会告警）。
- **控制面绑定口径**：`zlbench ui` 与 `zlbench agent` 默认监听全部接口（`0.0.0.0`/`::` 双栈），
  启动横幅打印**真实绑定地址**，绑全接口时输出显式安全告警（不再把 `0.0.0.0` 显示成本机回环）。
  `--host <ip>` 同时作用于 ui 与 agent（此前 agent 忽略该参数）；仅本机使用请绑定 `127.0.0.1`。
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

## 报表与监控生态直出

压测完成后可一键生成多模态报表：
- **独立 HTML 报表**：`./zlbench report result.json --html report.html`
- **Prometheus 指标**：`./zlbench report result.json --prom metrics.prom`
- **CI/CD PR 摘要**：`./zlbench report result.json --md summary.md`
- **Grafana 大屏**：`./zlbench report --grafana-dashboard > dashboard.json`
