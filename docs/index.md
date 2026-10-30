# ZLBench Wiki · 索引

> **纯 Zig 0.16 原生 · 商业级全协议压测与自动化质量门禁平台**
>
> 本文件是 `docs/wiki/` 目录的全量索引。Wiki 首页见 [Home](Home.md)。

---

## 速查导航

| 你想做的事 | 直接跳转 |
|:---|:---|
| 安装、编译、跑第一次压测 | [02 · 快速上手](02-quickstart.md) |
| 查 CLI 参数、退出码、环境变量 | [03 · CLI 参考](03-cli-reference.md) |
| 写 `zlbench.toml` 配置文件 | [13 · 配置参考](13-config-reference.md) |
| 理解整体架构与模块分层 | [01 · 架构总览](01-architecture.md) |
| 选协议（H1/H2/H3/WS/gRPC） | [04 · 协议引擎](04-protocols.md) |
| 选场景（run/ladder/soak/adaptive…） | [05 · 场景编排](05-scenarios.md) |
| 搭分布式集群、用 Agent | [06 · 分布式与集群](06-distributed-cluster.md) · [20 · Agent 协议](20-agent-protocol.md) |
| 接入 CI/CD 门禁 | [10 · CI/CD 集成](10-cicd-integration.md) · [21 · WebUI API](21-webui-api.md) |
| 启动 WebUI / 调 REST API | [21 · WebUI API 参考](21-webui-api.md) |
| 调内核参数、体检环境 | [15 · 环境诊断与调优](15-doctor-tuning.md) |
| 装 systemd 长驻服务 | [11 · 长驻部署](11-deployment.md) |
| 接入被测服务（nginx/Envoy…） | [22 · 插件与 SUT 接入](22-plugins-sut-guide.md) |
| 搞清度量口径、为什么结论可信 | [07 · 度量与测量严谨性](07-metrics-measurement.md) |
| 导出 HTML/Prometheus/CSV/Grafana | [08 · 报表与监控生态](08-reports-monitoring.md) |
| 理解安全护栏（绑定/令牌/白名单） | [09 · 安全姿态](09-security.md) |
| 做动态请求（UUID/计数器/会话变量） | [17 · 动态请求模板](17-request-templating.md) |
| 深入引擎内部机制 | [19 · 引擎内部机制深度解析](19-engine-internals.md) |
| 二次开发、Zig 0.16 注意事项、PR 清单 | [23 · 代码约定与贡献指南](23-code-conventions.md) |
| 查术语 | [16 · 术语表](16-glossary.md) |
| 排障、查 FAQ | [14 · 排障与 FAQ](14-troubleshooting-faq.md) |
| 看哪些是实验性/有限制 | [12 · 已知限制与实验特性](12-known-limitations.md) |

---

## 全量文档目录

### 入门

| # | 文档 | 描述 |
|:--|:---|:---|
| — | [Home](Home.md) | Wiki 首页：阅读路径、能力矩阵、版本依赖、仓库结构 |
| 02 | [快速上手](02-quickstart.md) | 环境准备、编译、验证测试、第一次压测、场景样例、WebUI 启动 |
| 03 | [CLI 参考](03-cli-reference.md) | 16 个子命令、通用选项（目标/协议/请求/分布式/导出/门禁）、URL 解析、退出码 |
| 13 | [配置参考](13-config-reference.md) | `zlbench.toml` 逐字段（target/cluster/ladder/soak/sla/baseline/adaptive）、校验错误、CLI vs TOML 优先级 |

### 架构与设计

| # | 文档 | 描述 |
|:--|:---|:---|
| 01 | [架构总览](01-architecture.md) | 10 层分层模型、模块职责速查、引擎层、WebUI 分层契约、执行流程、构建管线、设计原则 |
| 04 | [协议引擎](04-protocols.md) | 共用连接原语 conn_fsm、H1/H2/H3/WS/gRPC 引擎、HPACK/QPACK/Protobuf、地址双栈 |
| 19 | [引擎内部机制深度解析](19-engine-internals.md) | Worker 线程模型、各引擎状态机/数据结构/热路径、conn_fsm comptime 特化、地址解析 |

### 场景与编排

| # | 文档 | 描述 |
|:--|:---|:---|
| 05 | [场景编排](05-scenarios.md) | runner 统一执行抽象、run/ladder/soak/baseline/adaptive/capacity/chaos/transaction 八场景 |
| 17 | [动态请求模板](17-request-templating.md) | `{{uuid()}}`/`{{timestamp_ms()}}`/`{{counter()}}`/`{{var.KEY}}` 渲染、会话变量、fail-closed 错误 |

### 分布式与部署

| # | 文档 | 描述 |
|:--|:---|:---|
| 06 | [分布式与集群](06-distributed-cluster.md) | SSH vs Agent 模式、集群拓扑配置、cluster 子命令、远端执行原语、指标聚合口径 |
| 20 | [Agent 协议与 RPC 接口](20-agent-protocol.md) | Agent RPC 端点（health/dispatch/status/stop）、任务状态机、多任务槽、T0 屏障、停机语义 |
| 11 | [长驻部署](11-deployment.md) | systemd 安装、两个单元、env 文件 0600、回环 fail-closed、状态持久与硬化、停机语义 |
| 22 | [插件与被测服务接入指南](22-plugins-sut-guide.md) | nginx/Envoy/generic_http/zlstack 调优与接入、CI/CD 门禁模板、压测前检查清单 |

### CI/CD 与 API

| # | 文档 | 描述 |
|:--|:---|:---|
| 10 | [CI/CD 门禁集成](10-cicd-integration.md) | Web 控制台端点、作业模型、cURL 门禁脚本、GitHub Actions/GitLab CI 模板、阻塞 vs 异步 |
| 21 | [WebUI API 参考](21-webui-api.md) | REST API 完整端点、阻塞式/异步作业、WebSocket 推送、鉴权、cURL 速查 |

### 度量与报表

| # | 文档 | 描述 |
|:--|:---|:---|
| 07 | [度量与测量严谨性](07-metrics-measurement.md) | LatencyHistogram、DDSketch、区间分位、时序导出、/proc 采样、客户端饱和、置信区间、run_id |
| 08 | [报表与监控生态](08-reports-monitoring.md) | HTML/Prometheus/Markdown/CSV/JUnit/Grafana/时序/终端/JSON 九模态导出 |

### 安全

| # | 文档 | 描述 |
|:--|:---|:---|
| 09 | [安全姿态](09-security.md) | 控制面回环+fail-closed、常量时间令牌、SSRF 白名单、命令注入防护、413 上限、XSS、TLS、systemd 密钥卫生 |

### 诊断与调优

| # | 文档 | 描述 |
|:--|:---|:---|
| 15 | [环境诊断与内核调优](15-doctor-tuning.md) | doctor 检查项（OS/CPU/NUMA/fd/HugePages/TCP/NIC/eBPF）、判级规则、一键调优清单 |

### 开发与维护

| # | 文档 | 描述 |
|:--|:---|:---|
| 18 | [开发、构建与测试](18-development-testing.md) | 工具链、构建选项、单元测试、门禁脚本、扩展点、文件级模块索引、代码约定 |
| 23 | [代码约定与贡献指南](23-code-conventions.md) | 零分配/fail-closed/comptime 约定、Zig 0.16 注意事项、PR 审查清单、反模式 |

### 参考与排障

| # | 文档 | 描述 |
|:--|:---|:---|
| 12 | [已知限制与实验特性](12-known-limitations.md) | H3 实验性、事务链原型、TLS 默认关闭、分布式聚合近似、Agent 上限 16、版本 unknown |
| 14 | [排障与 FAQ](14-troubleshooting-faq.md) | 退出码速查、构建/配置/网络/结论/H3/分布式/控制面/FAQ |
| 16 | [术语表](16-glossary.md) | AIMD/CDF/conn_fsm/DDSketch/Endpoint/Envelope/fail-closed/HPACK/Knee-Point/QPACK/QUIC/RIC-KIC/run_id/SSRF/SUT/Saturation/T0 Barrier 等 |

---

## 文档分层指南

| 层次 | 文档编号 | 目标读者 |
|:---|:---|:---|
| **入门** | 02, 03, 13 | 新用户 |
| **架构理解** | 01, 04, 05, 19 | 架构师 / 技术决策者 |
| **运维部署** | 06, 11, 15, 20, 22 | 运维工程师 |
| **CI/CD 集成** | 10, 21 | DevOps 工程师 |
| **质量评估** | 07, 08, 12, 14 | SRE / 性能工程师 |
| **二次开发** | 18, 19, 23 | 平台开发者 |
| **参考手册** | 03, 13, 16, 17, 21 | 所有人 |

---

## 能力矩阵速览

| 维度 | 要点 |
|:---|:---|
| **纯 Native** | 100% 纯 Zig 0.16，零分配事件驱动；单文件自包含静态二进制，运行期无 Python/Shell 依赖 |
| **全协议栈** | HTTP/1.1、HTTP/2 端到端已验证；HTTP/3 (QUIC) **实验性**；WebSocket (RFC 6455)；gRPC (真实 HTTP/2 帧层 + Protobuf) |
| **IPv4/IPv6 双栈** | `[::1]` 语法、`AF_INET6`、DNS 双栈解析、`-6`/`-4` 偏好 |
| **分布式** | 轻量 Agent + T0 纳秒发射屏障，支持 500+ 发压机毫秒/微秒级齐发 |
| **自适应拐点** | 闭环 AIMD 加压逼近 Knee-Point 与 70% 安全容量，SLA 悬崖主动熔断 |
| **商业报表** | 暗黑玻璃拟态 HTML、OpenMetrics、Grafana JSON、Markdown，零网络/零 CDN 依赖 |
| **WebUI 大屏** | 单二进制内嵌 HTTP 服务与 60FPS Canvas 实时波形，在线下发/终止/监控 |
| **CI/CD 门禁** | 阻塞 API + 异步作业队列，SLA 达标 200、违规 412（Fail-Closed 阻断 PR） |

---

## 版本与依赖

- **语言/工具链**：Zig `0.16.0`（`build.zig.zon` 中 `minimum_zig_version`）。
- **产品版本**：默认 `0.5.0`（`-Dversion=` 可覆盖）。
- **仓库内依赖**：`zlcore`（POSIX 后端网络核心）、`zlquic`（hybrid QUIC 引擎）。
- **系统库**：OpenSSL 3.x（H1/H2/WS/gRPC 的 TLS）；ngtcp2（仅 HTTP/3 引擎链接需要）。

---

## 相关外部资源

- 项目主文档：[`../README.md`](../README.md)
- 配置模板：[`../zlbench.toml.example`](../zlbench.toml.example)
- 被测服务接入：[`../plugins/`](../plugins/)
- CI 集成模板：[`../ci/`](../ci/)
- 工程记录：[`../.planning/`](../.planning/)
