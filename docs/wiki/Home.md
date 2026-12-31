# zlbench wiki

> 状态：CURRENT（2026-12-11 源码核查）。`src/` 103 个 `.zig`、32,130 行；顶层测试 250 项命名
> + 2 项匿名（静态声明数）；本目录共 24 页（含本页）。测试与门禁脚本未在本次核查中运行。

`zlbench` 的文档。代码在 `../src/`，行为以代码和 `--help` 输出为准；本文档与代码不一致时，
按代码改文档。

## 页面

| # | 页面 | 内容 |
| :-- | :--- | :--- |
| 01 | [架构总览](01-architecture.md) | 目录与模块分层、依赖方向、构建管线 |
| 02 | [快速上手](02-quickstart.md) | 依赖、编译、测试、第一次压测 |
| 03 | [CLI 参考](03-cli-reference.md) | 子命令、通用选项、URL 解析、退出码 |
| 04 | [协议引擎](04-protocols.md) | H1/H2/H3/WebSocket/gRPC 的连接与帧处理 |
| 05 | [场景编排](05-scenarios.md) | run / ladder / soak / baseline / adaptive / capacity / chaos / transaction |
| 06 | [分布式与集群](06-distributed-cluster.md) | Agent 与 SSH 两种发压模式、T0 屏障、指标聚合 |
| 07 | [度量与测量](07-metrics-measurement.md) | 直方图、区间分位、饱和检测、置信区间、run_id |
| 08 | [报表与监控](08-reports-monitoring.md) | HTML、Markdown、Prometheus、CSV/JUnit、Grafana、时序导出 |
| 09 | [安全](09-security.md) | 控制面绑定、令牌鉴权、目标白名单、SSRF 与注入防护 |
| 10 | [CI/CD 门禁集成](10-cicd-integration.md) | REST 接口、cURL 门禁、GitHub Actions / GitLab CI 模板 |
| 11 | [systemd 部署](11-deployment.md) | ui/agent 单元、env 文件、硬化设置、停机语义 |
| 12 | [已知限制与实验特性](12-known-limitations.md) | TLS 默认不校验、H3 实验性、事务链原型、聚合近似 |
| 13 | [配置参考](13-config-reference.md) | `zlbench.toml` 字段、默认值、校验错误、CLI 与 TOML 优先级 |
| 14 | [排障与 FAQ](14-troubleshooting-faq.md) | 按退出码和错误串组织的症状、原因、修法 |
| 15 | [环境诊断与内核调优](15-doctor-tuning.md) | doctor 检查项、判级规则、sysctl/ulimit/NUMA 调优 |
| 16 | [术语表](16-glossary.md) | AIMD、knee point、T0 屏障、QPACK、fail-closed 等 |
| 17 | [动态请求模板](17-request-templating.md) | `{{uuid()}}`、`{{timestamp_ms()}}`、`{{counter()}}`、`{{var.KEY}}` |
| 18 | [开发、构建与测试](18-development-testing.md) | 构建选项、测试入口、门禁脚本、扩展点、模块索引 |
| 19 | [引擎内部机制](19-engine-internals.md) | Worker 线程模型、各引擎状态机与数据结构、热路径 |
| 20 | [Agent 协议](20-agent-protocol.md) | RPC 端点、任务状态机、多任务槽、停机语义 |
| 21 | [WebUI API](21-webui-api.md) | REST 端点、阻塞式与异步作业、WebSocket、鉴权 |
| 22 | [被测服务接入 Profile（文档）](22-plugins-sut-guide.md) | nginx/Envoy/generic_http/zlstack 的调优与接入说明 |
| 23 | [代码约定](23-code-conventions.md) | 零分配、fail-closed、comptime 约定、Zig 0.16 注意事项 |

## 版本与依赖

- Zig `0.16.0`（`build.zig.zon` 的 `minimum_zig_version`）
- 产品版本默认 `0.5.0`，`-Dversion=` 可覆盖
- 仓库内依赖：`zlcore`（POSIX 后端网络核心）、`zlquic`（QUIC 引擎，供 HTTP/3 使用）
- 系统库：OpenSSL 3.x（`libssl`/`libcrypto`，动态链接，H1/H2/WS/gRPC 的 TLS）。HTTP/3 用 zlquic
  native 引擎，不链接 ngtcp2。

## 仓库顶层

```
zlbench/
├── src/            引擎、场景、编排、统计、报表、WebUI、安全
├── scripts/        测试用门禁脚本，不参与运行时
├── ci/             外部项目的 CI 集成模板
├── plugins/        被测服务接入 Profile（文档）
├── docs/           本目录
├── build.zig       Zig 构建脚本
├── build.zig.zon   依赖声明（zlcore, zlquic）
├── zlbench.toml    压测配置
└── README.md       仓库说明
```

## 相关文件

- [仓库说明](../../README.md)
- [配置模板](../../zlbench.toml.example)
- [被测服务接入](../../plugins/)
- [CI 模板](../../ci/)
