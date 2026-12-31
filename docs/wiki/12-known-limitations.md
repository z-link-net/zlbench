# 12 · 已知限制与实验特性

当前实现的边界，包括实验性、未验证和近似口径的部分，按条目列出。

## 1. HTTP/3 = 实验性（不纳入硬门禁）

- H3 客户端使用手写 QPACK：静态表已实现，动态表仅覆盖客户端解码方向
  （`proto/qpack_dyn.zig`）；请求头仍用静态表编码。
- 未实现：trailers 动态编码、push、DATAGRAM、连接迁移、decoder stream 的
  Section Ack / Stream Cancel。
- 证书校验需显式开启：H3 与 H1/H2 都支持 `--verify-tls`；H3 的 ML-DSA-65
  证书（自签、叶+CA 或中间 CA 链）还需 `--ca-file` + `--allow-mldsa`，缺少参数时 fail-closed 拒绝；
  服务端下发 OCSP staple 时客户端会校验证书状态与签名；`--crl-file` 可启用 CRL 吊销检查。
- 互操作证据：`scripts/h3_interop_smoke.sh` + aioquic（内部为 pylsqpack 严格解码器）。
  静态表编码的请求 HEADERS 可被对端解出（4 个伪头逐字正确），本机回环双向零失败。
  该证据只覆盖这一次冒烟的方向（单响应形态、本机回环、不校验证书），不代表整体 RFC 符合度。
- 与严格服务端（nginx / quic-go）排查互通问题时，可设 `ZLBENCH_H3_QPACK_CAP0=1`，
  令客户端宣告 `QPACK_MAX_TABLE_CAPACITY=0`，排除动态表容量协商的干扰。
- 单次冒烟不足以拦住稳定回归，因此 H3 不纳入硬门禁。关键路径用 H1/H2。

## 2. 事务链（transaction）= 原型

- `scenarios/transaction.zig` 的步骤解析与 JSON 字段提取已实现，`template.zig` 的
  动态变量（`{{uuid()}}` / `{{timestamp_ms()}}` / `{{counter()}}` / `{{var.<key>}}`）可用。
  机制与用法见 [动态请求模板](17-request-templating.md)。
- 多步串联尚未接入执行引擎：`zlbench transaction` 当前等价于单请求 `run`。
- 传入 `{"steps": ...}` 会被 fail-closed 拒绝（退出码 2），不会把单请求指标当作事务链指标。

## 3. TLS 证书校验默认关闭（opt-in）

- 默认 `SSL_VERIFY_NONE`，因为压测常针对自签名测试端点。未启用时运行前打印告警。
- 需要校验时对 `https`/`wss`/`grpcs` 显式传 `--verify-tls`（证书链 + 系统根 + 主机名匹配），
  H3 同样生效。
- H3 的 ML-DSA-65 证书（自签、叶+CA 或中间 CA 链）需再传 `--ca-file` 与 `--allow-mldsa`，见 §1。

## 4. 分布式聚合为加权近似

- 多 Agent 指标聚合是各节点窗口内 QPS / 分位数的加权合并，为近似估计，不是全局精确重算
  （`cluster.zig` 源码注释已标注）。
- 分位靠合并各节点上报的直方图桶；节点未上报桶时只能落到 `max_ns` 兜底，精度下降。
- `--timeseries` 与客户端饱和检测在分布式下自动跳过并告警（各节点只做本地区间采样），
  不输出无法保证口径的曲线与判定。

## 5. 控制面默认回环；非回环无令牌拒绝启动

- `ui` / `agent` 默认只监听 `127.0.0.1`；绑定非回环地址而无令牌时**拒绝启动**
  （退出码 2，fail-closed，2026-12-20 恢复；2026-12-11 曾短暂放宽为只告警）。
- 无令牌的控制面一旦对外可达，任何人都能派发压测，所以令牌不是可选项而是部署前提。
- 跨机访问的方式：`ZLBENCH_API_TOKEN=<token>` + 显式 `--host`。
- 显式承担风险：`ZLBENCH_INSECURE_UNAUTH_BIND=1` 可放行未鉴权非回环绑定，
  启动横幅会打印 `[WARN]`；该值只接受精确 `1`，不做 truthy 解析。

## 6. Agent 并发任务上限 16

- `--max-tasks` 上限 16。再往上瓶颈在 CPU 与网卡队列，不在槽位；16 覆盖一机多 IP
  多队列的发压场景。超额度时 `task/dispatch` 返回 429，不排队。

## 7. 版本 / sha 可能为 unknown

- `build.zig::detectGitSha` 从 `.git`（HEAD → ref → packed-refs）尽力读取真实 sha，
  读不到写 `unknown`，不回退到时间戳伪值。非 git 环境构建（如 tarball）的报告中
  git_sha 就是 `unknown`，属于标注而非缺陷。CI 用 `-Dgit-sha=` 显式注入。

## 8. 运行时脚本依赖的边界

- 产品运行时不依赖外部脚本：`zlbench` 二进制不依赖 Python/Shell（OpenSSL 动态链接系统库）。
- `scripts/` 下的门禁需要外部环境（`python3`、`nginx`、`curl`、`aioquic` 等）；
  `h3_interop_smoke.sh` + `h3_aioquic_server.py` 需要 Python 依赖且不入门禁，
  只在测试与流水线阶段使用，不参与产品运行。

## 9. 依赖前置：OpenSSL

- OpenSSL 3.x 头文件与库必需（H1/H2/WS/gRPC 的 TLS）。
- HTTP/3 已切换至纯 Zig 原生 `zlquic` 引擎，不再依赖 `ngtcp2`。

## 10. `-b` 短选项语义随子命令而变

`-b` 在不同子命令下可能是 bind（源地址）或其他含义，以各子命令 `--help` 为准，
不要跨场景套用。

## 相关页面

- 协议实现细节 → [协议引擎](04-protocols.md)
- 测量口径边界 → [度量与测量](07-metrics-measurement.md)
- 分布式聚合 → [分布式与集群](06-distributed-cluster.md)
- 安全默认值 → [安全](09-security.md)
