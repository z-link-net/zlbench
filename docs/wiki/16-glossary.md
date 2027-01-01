# 16 · 术语表

zlbench 文档与代码中反复出现的术语、口径与缩写，按字母与主题排序。

## A–D

**AIMD（Additive Increase Multiplicative Decrease）**
`adaptive` 的闭环加压策略：达标时线性上探并发，退化时按 `backoff_ratio`（默认 0.75）乘性回退，
逼近容量拐点。见 [场景编排](05-scenarios.md) §5。

**CDF（Cumulative Distribution Function）**
HTML 报表内嵌的延迟累积分布曲线。见 [报表与监控](08-reports-monitoring.md) §2。

**conn_fsm**
`engine/conn_fsm.zig`，H1/H2/H3 共用的连接生命周期原语（退避、非阻塞建链、TLS 握手、静默超时），
用 comptime `anytype` 做零开销特化。见 [协议引擎](04-protocols.md) §1。

**constant-time 令牌比较（常量时间）**
`security::tokenEquals` 逐字节全量比对，不因首个不同字节提前返回而泄漏时序，防逐字节爆破。
见 [安全](09-security.md) §2。

**DDSketch**
`stats/ddsketch.zig`，相对误差有上界、可精确合并的分布式分位数摘要（对数桶，误差 ≤ α）。
见 [度量与测量](07-metrics-measurement.md) §2。

## E–L

**Endpoint（发流端点）**
`(ssh_host, bind_ip)` 组合。一台发压机的多个 VIP 展开为多个 endpoint，节点去重按 `ssh_host`。
见 [配置参考](13-config-reference.md) §2。

**Envelope（gRPC 5 字节帧头）**
gRPC 消息前缀：1 字节压缩标志 + 4 字节大端长度，其后接 Protobuf 消息体。
见 [协议引擎](04-protocols.md) §6。

**fail-closed（失败即阻断）**
遇到不确定、越界或未验证的情况默认拒绝并显式失败，不静默放行。典型场景：非回环无令牌拒启、
`--allow-mldsa` 缺少 `--ca-file`/`--verify-tls` 拒绝、sha 不符拒绝 deploy、`steps` 未接线拒绝、
饱和样本判无效。见 [安全](09-security.md)、[已知限制](12-known-limitations.md)。

**HPACK**
HTTP/2 头部压缩编解码（RFC 7541），`proto/hpack.zig` 做零堆分配的静态编码。
见 [协议引擎](04-protocols.md) §3。

## K–M

**Knee-Point（拐点）**
`adaptive` 探测的容量拐点：并发继续上升但 QPS 不再增长（甚至下降）、P99 陡升的转折点。
安全容量取拐点的约 70%。见 [场景编排](05-scenarios.md) §5。

**Loopback Bind（回环绑定）**
`ui`/`agent` 默认只监听 `127.0.0.1`；绑非回环且无令牌时 fail-closed 拒绝启动（退出码 2），仅 `ZLBENCH_INSECURE_UNAUTH_BIND=1` 可显式旁路。
见 [安全](09-security.md) §1。

## P–Q

**Pipeline（H1）**
HTTP/1.1 单连接上的在飞多请求（`-P`）；in-flight 记账用 FIFO 环（`sample_head` 取模）。
见 [协议引擎](04-protocols.md) §2。

**Prometheus / OpenMetrics**
指标暴露格式。zlbench 导出 `zlbench_latency_ms_bucket/_sum/_count` 累积直方图桶，使 Prometheus
侧可跨实例聚合，也可用 `histogram_quantile()` 复核。见 [报表与监控](08-reports-monitoring.md) §3。

**QPACK**
HTTP/3 头部压缩（RFC 9204）。zlbench 实现静态表，以及客户端解码方向的最小动态表；请求头仍用
静态表编码。见 [协议引擎](04-protocols.md) §4、[已知限制](12-known-limitations.md) §1。

**QUIC**
基于 UDP 的加密传输协议，HTTP/3 的承载层。zlbench 经 `zlquic` 引擎接入。

## R–S

**RIC / KIC（Required / Known Insert Count）**
QPACK 动态表同步机制：响应头块解码所需的最小 Insert Count（RIC）与本地已知 Insert Count（KIC）。
见 `proto/qpack_dyn.zig`。

**run_id**
`stats/environ.zig` 为每次运行生成的标识，用于对齐日志、报告、soak 采样与 Prometheus 序列。
见 [度量与测量](07-metrics-measurement.md) §8。

**SSRF 防护 / 目标白名单**
`ZLBENCH_TARGET_ALLOWLIST` 收敛可派发目标；云元数据与链路本地地址（`169.254.*`、`fe80::/10`、
`metadata*`）始终拒绝。见 [安全](09-security.md) §3。

**SUT（System Under Test）**
被测系统。其版本可经 `ZLBENCH_SUT_SHA` 注入报告，用于跨仓库排查。

**Saturation（客户端饱和检测）**
运行期判定发压机自身是否先饱和（CPU / softnet drop / 重传 / fd），命中则样本 `valid=false`，
该样例不进入结论。见 [度量与测量](07-metrics-measurement.md) §6。

**Stream（H2/H3）**
单连接上的多路复用逻辑流（`-s`）。H2 的 in-flight 用流槽位数组扫描。
见 [协议引擎](04-protocols.md) §3。

## T–W

**T0 Barrier（纳秒发射屏障）**
`cluster.zig` 用墙钟算出统一的将来发射时刻 `T0 = wallNs() + 3s`（`--start-at-ns` 非 0 时取该值），
各节点按墙钟等到点齐发（20ms 步长 sleep，期间响应停止请求），省掉 SSH 拉起进程的启动偏移。
见 [分布式与集群](06-distributed-cluster.md) §5。

**TaskSlot（Agent 任务槽）**
Agent 进程内每个并发任务占一个独立槽（`--max-tasks` 默认 1，上限 16）；满则 `dispatch` 返回 429。

**interval percentile（区间分位）**
相邻两次累积直方图快照相减得到的每区间分位（3 槽轮转 + `seq` 校验），避免累积稀释。
见 [度量与测量](07-metrics-measurement.md) §3。

## 缩写字母表

| 缩写 | 全称 |
|:---|:---|
| AIMD | Additive Increase Multiplicative Decrease |
| CDF | Cumulative Distribution Function |
| fd | file descriptor |
| HDR | High Dynamic Range（分桶思想，本项目为分段线性桶） |
| H1/H2/H3 | HTTP/1.1 / HTTP/2 / HTTP/3 |
| HPACK / QPACK | HTTP/2 / HTTP/3 头部压缩 |
| KIC / RIC | Known / Required Insert Count |
| mss/mtu | Maximum Segment/Transmission Unit |
| NUMA | Non-Uniform Memory Access |
| QPS | Queries Per Second |
| SLA | Service Level Agreement |
| SSRF | Server-Side Request Forgery |
| SUT | System Under Test |
| TLS | Transport Layer Security |
| TSO/BDP | TCP Segmentation Offload / Bandwidth-Delay Product |

## 相关页面

- 全局导航 → [Home](Home.md)
- 架构与设计原则 → [架构总览](01-architecture.md)
- 能力边界与实验特性 → [已知限制与实验特性](12-known-limitations.md)
