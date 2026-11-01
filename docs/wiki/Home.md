# ZLBench Repo Wiki

> 面向 **zlbench** —— 纯 Zig 0.16 原生、商业级全协议压测与自动化质量门禁平台 —— 的仓库知识库。
> 本页是导航索引；各主题细节见下方分区链接。所有内容以当前源码为准，若与 `README.md`
> 有冲突，以代码和 `--help` 输出为准。

`zlbench` 以单个静态编译、零外部脚本依赖的二进制，提供对标 `wrk`（HTTP/1.1）与
`h2load`（HTTP/2）的极速压测能力，并内建分布式集群调度、自适应闭环拐点探测、
可视化大屏，以及面向外部项目 CI/CD 流程的自动化门禁 REST API。

---

## 阅读路径建议

| 你是谁 | 建议阅读顺序 |
|:---|:---|
| 第一次接触 zlbench | [快速上手](02-quickstart.md) → [CLI 参考](03-cli-reference.md) → [配置参考](13-config-reference.md) |
| 需要理解整体设计 | [架构总览](01-architecture.md) → [协议引擎](04-protocols.md) → [场景编排](05-scenarios.md) |
| 搭分布式压测集群 | [分布式与集群](06-distributed-cluster.md) → [Agent 协议](20-agent-protocol.md) → [环境诊断与调优](15-doctor-tuning.md) → [长驻部署](11-deployment.md) |
| 关心结论是否可信 | [度量与测量严谨性](07-metrics-measurement.md) → [已知限制](12-known-limitations.md) |
| 接入自家 CI/CD 门禁 | [CI/CD 集成](10-cicd-integration.md) → [WebUI API 参考](21-webui-api.md) → [报表与监控](08-reports-monitoring.md) → [安全姿态](09-security.md) |
| 想二次开发 / 扩展 | [架构总览](01-architecture.md) → [引擎内部机制](19-engine-internals.md) → [代码约定](23-code-conventions.md) → [开发、构建与测试](18-development-testing.md) |
| 构造动态请求 / 登录态串联 | [动态请求模板](17-request-templating.md) → [场景编排](05-scenarios.md) §8 |
| 接入被测服务 | [插件与 SUT 接入](22-plugins-sut-guide.md) → [CLI 参考](03-cli-reference.md) → [环境诊断](15-doctor-tuning.md) |
| 遇到问题排查 | [排障与 FAQ](14-troubleshooting-faq.md) → [术语表](16-glossary.md) |

---

## 页面目录

| # | 主题 | 内容摘要 |
|:--|:---|:---|
| — | [Home（本页）](Home.md) | 导航索引与阅读路径 |
| 01 | [架构总览](01-architecture.md) | 目录结构、模块分层、依赖关系、构建管线 |
| 02 | [快速上手](02-quickstart.md) | 环境依赖、编译、验证测试、常用命令速查 |
| 03 | [CLI 参考](03-cli-reference.md) | 子命令、通用选项、URL 解析、协议选择、退出码 |
| 04 | [协议引擎](04-protocols.md) | HTTP/1.1、HTTP/2、HTTP/3、WebSocket、gRPC 引擎与连接原语 |
| 05 | [场景编排](05-scenarios.md) | run / ladder / soak / baseline / adaptive / capacity / chaos / transaction |
| 06 | [分布式与集群](06-distributed-cluster.md) | Agent Daemon、T0 纳秒屏障、6-IP 发流、指标聚合 |
| 07 | [度量与测量严谨性](07-metrics-measurement.md) | HDR/DDSketch、区间分位、饱和检测、置信区间、环境元数据 |
| 08 | [报表与监控生态](08-reports-monitoring.md) | HTML、Markdown、Prometheus、CSV/JUnit、Grafana、时序导出 |
| 09 | [安全姿态](09-security.md) | 控制面绑定、令牌鉴权、目标白名单、SSRF/注入防护 |
| 10 | [CI/CD 门禁集成](10-cicd-integration.md) | REST API、cURL 门禁、GitHub Actions / GitLab CI 模板 |
| 11 | [长驻部署（systemd）](11-deployment.md) | ui/agent 单元安装、env 文件、硬化与停机语义 |
| 12 | [已知限制与实验特性](12-known-limitations.md) | TLS 校验、H3 实验性、事务链原型、聚合近似口径 |
| 13 | [配置参考（zlbench.toml）](13-config-reference.md) | 逐字段配置项/默认值/校验错误、endpoint 展开、CLI 与 TOML 优先级 |
| 14 | [排障与 FAQ](14-troubleshooting-faq.md) | 按退出码/错误串组织的 症状→根因→修复，覆盖构建/运行/分布式/控制面/门禁 |
| 15 | [环境诊断与内核调优](15-doctor-tuning.md) | doctor 检查项清单、判级规则、一键 sysctl/ulimit/NUMA 调优 |
| 16 | [术语表](16-glossary.md) | AIMD/Knee-Point/T0 屏障/QPACK/DDSketch/fail-closed 等术语与缩写 |
| 17 | [动态请求模板](17-request-templating.md) | `{{uuid()}}/{{timestamp_ms()}}/{{counter()}}/{{var.KEY}}` 渲染、会话变量、fail-closed 错误 |
| 18 | [开发、构建与测试](18-development-testing.md) | `zig build`/`test`、scripts/ci 门禁清单、扩展点与文件级模块索引 |
| 19 | [引擎内部机制深度解析](19-engine-internals.md) | Worker 线程模型、各引擎状态机/数据结构/热路径设计、连接原语 comptime 特化 |
| 20 | [Agent 协议与 RPC 接口](20-agent-protocol.md) | Agent HTTP RPC 端点、任务状态机、多任务槽、T0 纳秒屏障、停机语义 |
| 21 | [WebUI API 参考](21-webui-api.md) | REST API 完整端点、阻塞式/异步作业、WebSocket 推送、鉴权、cURL 速查 |
| 22 | [插件与被测服务接入指南](22-plugins-sut-guide.md) | nginx/Envoy/generic_http/zlstack 调优与接入、压测前检查清单 |
| 23 | [代码约定与贡献指南](23-code-conventions.md) | 零分配/fail-closed/comptime 约定、Zig 0.16 注意事项、PR 审查清单、反模式 |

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
| **JSON 输出规范** | `--json` 机器可读输出统一走 stdout（`metrics.printStdout`），人类可读表格/错误走 stderr，CI 重定向不丢 JSON |
| **WS/gRPC 多线程** | WebSocket 与 gRPC 引擎独立多线程池（`WsGrpcThreadCtx`），每线程独立 epoll + 连接子集，充分利用多核 |
| **FutexMutex** | WebUI 控制面用基于 Linux futex 的互斥量（3 状态协议 + 短自旋 + futex 睡眠），替代 SpinLock 避免 CPU 空转 |

---

## 版本与依赖

- **语言/工具链**：Zig `0.16.0`（`build.zig.zon` 中 `minimum_zig_version`）。
- **产品版本**：默认 `0.5.0`（`-Dversion=` 可覆盖）。
- **仓库内依赖**：
  - `zlcore` —— POSIX 后端网络核心（压测机走标准 Linux 协议栈，不需要 AF_XDP/zlstack 驱动）。
  - `zlquic` —— hybrid QUIC 引擎（ngtcp2 + crypto），供 HTTP/3 使用。
- **系统库**：OpenSSL 3.x（`libssl`/`libcrypto`，H1/H2/WS/gRPC 的 TLS）；ngtcp2（仅 HTTP/3 引擎链接需要）。

---

## 仓库顶层结构

```
zlbench/
├── src/            纯 Zig 原生平台代码库（引擎/场景/编排/统计/报表/WebUI/安全）
├── scripts/        纯测试用途 CI 门禁脚本（不参与产品运行时）
├── ci/             跨项目 CI/CD 流水线集成模板
├── plugins/        外部被测服务 (SUT) 调优与接入指南（nginx/envoy/generic_http/zlstack）
├── docs/           系统架构与使用指南
│   └── wiki/       本 Wiki 文档集（含深度技术文档）
├── build.zig       Zig 0.16 构建与依赖配置
├── build.zig.zon   依赖声明（zlcore, zlquic）
├── zlbench.toml    统一声明式压测配置
└── README.md       产品级商业平台架构文档
```

> **口径说明**：`zlbench` 运行时二进制零外部脚本依赖；`scripts/` 与 `ci/` 下的脚本
> 仅用于测试与流水线集成，不参与产品运行时。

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

## 相关外部资源

- 项目主文档：[`../README.md`](../README.md)（产品级架构文档）
- 配置模板：[`../zlbench.toml.example`](../zlbench.toml.example)
- 被测服务接入：[`../plugins/`](../plugins/)
- CI 集成模板：[`../ci/`](../ci/)
- 工程记录：[`../.planning/`](../.planning/)
