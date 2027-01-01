# zlbench 文档索引

> 架构图：[archify/zlbench-architecture.html](archify/zlbench-architecture.html)

`docs/wiki/` 下全部页面的索引。Wiki 首页见 [Home](wiki/Home.md)。

## 按任务查

| 要做的事 | 页面 |
| :--- | :--- |
| 编译、跑第一次压测 | [02 快速上手](wiki/02-quickstart.md) |
| 查参数、退出码、环境变量 | [03 CLI 参考](wiki/03-cli-reference.md) |
| 写 `zlbench.toml` | [13 配置参考](wiki/13-config-reference.md) |
| 看模块分层与依赖 | [01 架构总览](wiki/01-architecture.md) |
| 选协议 | [04 协议引擎](wiki/04-protocols.md) |
| 选场景 | [05 场景编排](wiki/05-scenarios.md) |
| 搭分布式集群 | [06 分布式与集群](wiki/06-distributed-cluster.md) · [20 Agent 协议](wiki/20-agent-protocol.md) |
| 接 CI/CD 门禁 | [10 CI/CD 集成](wiki/10-cicd-integration.md) · [21 WebUI API](wiki/21-webui-api.md) |
| 调内核参数、体检环境 | [15 环境诊断与调优](wiki/15-doctor-tuning.md) |
| 装 systemd 服务 | [11 systemd 部署](wiki/11-deployment.md) |
| 接入被测服务 | [22 被测服务接入 Profile（文档）](wiki/22-plugins-sut-guide.md) |
| 搞清楚度量口径 | [07 度量与测量](wiki/07-metrics-measurement.md) |
| 导出 HTML/Prometheus/CSV/Grafana | [08 报表与监控](wiki/08-reports-monitoring.md) |
| 了解安全护栏 | [09 安全](wiki/09-security.md) |
| 做动态请求、会话变量 | [17 动态请求模板](wiki/17-request-templating.md) |
| 看引擎内部实现 | [19 引擎内部机制](wiki/19-engine-internals.md) |
| 二次开发、Zig 0.16 注意事项 | [18 开发、构建与测试](wiki/18-development-testing.md) · [23 代码约定](wiki/23-code-conventions.md) |
| 查术语 | [16 术语表](wiki/16-glossary.md) |
| 排障 | [14 排障与 FAQ](wiki/14-troubleshooting-faq.md) |
| 看实验性与边界 | [12 已知限制与实验特性](wiki/12-known-limitations.md) |

## 全部页面

| # | 页面 | 内容 |
| :-- | :--- | :--- |
| — | [Home](wiki/Home.md) | 导航、版本依赖、仓库结构 |
| 01 | [架构总览](wiki/01-architecture.md) | 分层模型、模块职责、WebUI 分层契约、构建管线 |
| 02 | [快速上手](wiki/02-quickstart.md) | 依赖、编译、测试、场景样例、WebUI |
| 03 | [CLI 参考](wiki/03-cli-reference.md) | 子命令、通用选项、URL 解析、退出码 |
| 04 | [协议引擎](wiki/04-protocols.md) | conn_fsm、H1/H2/H3/WS/gRPC、HPACK/QPACK/Protobuf、双栈 |
| 05 | [场景编排](wiki/05-scenarios.md) | runner 执行抽象与八个场景 |
| 06 | [分布式与集群](wiki/06-distributed-cluster.md) | SSH 与 Agent 模式、拓扑配置、cluster 子命令、聚合口径 |
| 07 | [度量与测量](wiki/07-metrics-measurement.md) | 直方图、区间分位、/proc 采样、服务端采样、客户端/服务端时序配对、产物索引、饱和检测、置信区间、run_id |
| 08 | [报表与监控](wiki/08-reports-monitoring.md) | HTML/Markdown/Prometheus/CSV/JUnit/Grafana/时序/终端/JSON |
| 09 | [安全](wiki/09-security.md) | 回环绑定、无令牌 fail-closed、Host/同源/Content-Type 访问控制、导入鉴权、SSRF 白名单、注入防护、413、XSS、SSH accept-new |
| 10 | [CI/CD 集成](wiki/10-cicd-integration.md) | 端点、作业模型、cURL 脚本、Actions/GitLab 模板、阻塞与异步 |
| 11 | [systemd 部署](wiki/11-deployment.md) | 单元安装、env 0600、状态持久、硬化、停机语义 |
| 12 | [已知限制与实验特性](wiki/12-known-limitations.md) | H3、事务链、TLS 默认关闭、聚合近似、Agent 上限 |
| 13 | [配置参考](wiki/13-config-reference.md) | 逐字段配置、校验错误、CLI 与 TOML 优先级 |
| 14 | [排障与 FAQ](wiki/14-troubleshooting-faq.md) | 退出码、构建/配置/网络/结论/H3/分布式/控制面问题 |
| 15 | [环境诊断与调优](wiki/15-doctor-tuning.md) | doctor 检查项、判级规则、调优命令 |
| 16 | [术语表](wiki/16-glossary.md) | 术语与缩写 |
| 17 | [动态请求模板](wiki/17-request-templating.md) | 模板函数、会话变量、fail-closed 错误 |
| 18 | [开发、构建与测试](wiki/18-development-testing.md) | 工具链、构建选项、测试、门禁、扩展点、模块索引 |
| 19 | [引擎内部机制](wiki/19-engine-internals.md) | Worker 模型、各引擎状态机与热路径 |
| 20 | [Agent 协议](wiki/20-agent-protocol.md) | RPC 端点、任务状态机、多任务槽、T0 屏障 |
| 21 | [WebUI API](wiki/21-webui-api.md) | REST 端点、作业、WebSocket、鉴权、cURL 示例 |
| 22 | [被测服务接入 Profile（文档）](wiki/22-plugins-sut-guide.md) | nginx/Envoy/generic_http/zlstack 调优与接入说明 |
| 23 | [代码约定](wiki/23-code-conventions.md) | 零分配、fail-closed、comptime、Zig 0.16、审查清单 |

## 相关文件

- [仓库说明](../README.md)
- [配置模板](../zlbench.toml.example)
- [被测服务接入](../plugins/)
- [CI 模板](../ci/)
