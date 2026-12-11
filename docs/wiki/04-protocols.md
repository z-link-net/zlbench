# 04 · 协议引擎

zlbench 原生实现 5 条数据通路：HTTP/1.1、HTTP/2、HTTP/3 (QUIC)、WebSocket、gRPC。所有引擎共享
连接生命周期原语（`conn_fsm.zig`），热路径不分配堆内存、per-worker epoll、失败按 fail-closed 记账。

> 验证现状：H1/H2 端到端由 nginx 集成门禁验证；H3 为实验性（见 [已知限制](12-known-limitations.md)）；
> WebSocket 与 gRPC 为原生非阻塞实现。

---

## 1. 共用连接原语 `engine/conn_fsm.zig`

三协议（H1/H2/H3）共用的连接生命周期原语，从各引擎抽出重复部分：

- **指数退避重连**：`reconnect_attempts` / `next_retry_ns`。
- **非阻塞 TCP 建链** + **TLS 客户端握手**（`ssl` / `ssl_ctx` / `hs_start_ns` / `hs_done`）。
- **静默超时判据**（`last_activity_ns`）：与状态无关的"这条连接该不该收"判据。

实现手法：一律用 `anytype`（comptime 特化）接收连接对象，不引入虚表与运行时间接调用，生成的机器码与
各协议原地内联同名逻辑等价；字段名即契约，缺字段直接编译失败。

**有意不抽的两处**（强行统一反而更难审阅）：

- `maintain` 的 expecting 谓词：H1 看 `in_flight`、H2 看 `active_stream_count`、H3 看 `handshaking/active`，状态机拓扑不同。
- in-flight 记账：H1 是 FIFO 环（`sample_head` 取模），H2/H3 是流槽位数组扫描。

---

## 2. HTTP/1.1（`engine/http1.zig` + `engine/http1/`）

- **连接池与 Pipeline**：`-P/--pipeline` 控制每连接在飞请求数。
- **`http1/session.zig`** —— 请求 FIFO 与 warmup/measurement epoch 记账。pipelining 下"一个请求一个
  epoch"的配对规则决定指标是否计入；提交/完成/失败三条路径的守恒式必须一致，故独立成文件便于审阅。
- **`http1/response.zig`** —— 响应解析（状态行、头、体边界）。
- 服务端 `Connection: close` / keepalive 收链行为由 `scripts/test_h1_keepalive_close.sh` 做回归（nginx `keepalive_requests` 多档）。

---

## 3. HTTP/2（`engine/http2.zig` + `engine/http2/`）

多路复用流引擎，拆成 4 个关注点独立文件：

| 文件 | 职责 |
|:---|:---|
| `frames.zig` | 帧解码与流终态：SETTINGS/HEADERS/DATA/GOAWAY 分派、状态回收。收帧侧唯一指标出口是 `completeStream`；GOAWAY 后停止开新流但不算错误 |
| `flow.zig` | 流控窗口记账与 WINDOW_UPDATE 发送：连接级 + 流级"已消费未回报"计数攒到阈值才发帧，避免每收一个 DATA 就回一帧占掉发送带宽 |
| `slots.zig` | 流槽位与开流准入守卫：`canOpenStream` 纯函数集中 RFC 7540 §5.1.1 三条 fail-closed 判据（流 ID 上限、并发流上限、HEADERS 帧缓冲容量）；slot 的 epoch/measured 记账决定指标是否计入 |
| `request.zig` | 请求构造（伪头 + 普通头 → HPACK 编码） |

**HPACK**（`proto/hpack.zig`）：RFC 7541 静态表编码器与解析器，按静态表查表、零堆分配；霍夫曼编码
复用 `zlquic.http3.huffman`。`-s/--streams` 控制每连接并发流。

---

## 4. HTTP/3 / QUIC（`engine/http3.zig` + `engine/http3/`）【实验性】

基于 zlquic native 引擎的 HTTP/3 客户端。原 1549 行的 `http3.zig` 已按关注点拆分：

| 文件 | 职责 |
|:---|:---|
| `quic_setup.zig` | QUIC 连接装配 + H3 控制流建立：`NativeConnection.initClient` 建连接对象、传输参数宣告；按 RFC 9114 §6.2 打开控制流与 QPACK 单向流。只在建链期跑一次 |
| `callbacks.zig` | zlquic native 客户端回调（普通 Zig 函数，无 C ABI）：`onCryptoData` 推进 TLS 握手、安装密钥，流数据收讫、连接 ID 维护、Retry 与版本协商。通过 ctx 指针取回 `*Http3Conn` |
| `parser.zig` | H3 响应解析：QPACK 头部块解码 + trailers / Content-Length / 204·304 语义校验。不引用 Http3Conn 成员，只依赖 std 与 qpack |
| `slots.zig` | H3 流槽位与 in-flight 扫描 |

### 编解码依赖

- **QPACK 静态表**（`proto/qpack.zig`）：响应头解码，`threadlocal` 32KB 临时区复用，避免每响应在栈上压 32KB 帧。解码器复用 `zlquic.http3.qpack`。
- **QPACK 动态表**（`proto/qpack_dyn.zig`）：RFC 9204 §2-4 的动态表支持，只做客户端解码方向——响应头的
  动态索引引用、encoder stream 插入指令解析、RIC/KIC 同步。**不实现**：客户端编码方向动态插入（请求头
  仍用静态表）、decoder stream 的 Section Ack / Stream Cancel（基准测试连接生命周期短，无需 ACK）。
- **QPACK 互操作模式**：默认控制流 SETTINGS 宣告动态表容量；设 `ZLBENCH_H3_QPACK_CAP0=1`
  （非 `0` 即生效）时改为宣告 `QPACK_MAX_TABLE_CAPACITY=0`，用于与 nginx / quic-go 等严格
  服务端排查动态表相关的互通问题（`engine/http3/quic_setup.zig`）。
- **QUIC TLS 1.3**（`proto/quic_client_tls.zig`）：纯 Zig 手写 TLS，密钥派生 + Finished 校验，并复用
  zlquic 的证书链/主机名校验。`--h3 --verify-tls` 可用；实验性 ML-DSA-65 自签证书需再传 `--ca-file` 与 `--allow-mldsa`。

> H3 互操作冒烟：`scripts/h3_interop_smoke.sh` + aioquic（内部 pylsqpack 严格解码器）验证静态表编码的
> 请求 HEADERS 可被对端完整解出。只覆盖该方向，不证明整体 RFC 符合度，故不纳入硬门禁。

---

## 5. WebSocket（`engine/websocket.zig`）

RFC 6455 非阻塞 epoll 双向流引擎。

- **`proto/websocket_frame.zig`** —— 帧编解码：`Opcode`（continuation/text/binary/close/ping/pong）、客户端掩码、SHA1 握手（`Sec-WebSocket-Accept` 计算）。
- **多线程模型**：每 Worker 线程运行独立引擎实例，管理自己的连接子集与 epoll（见 `scenarios/runner.zig`
  的 `WsGrpcThreadCtx`）。连接按 `connections / threads` 分配到各线程，控制线程 50ms 轮询检查超时与信号，
  结束时 `stop_flag.store(true)` 通知所有线程收尾。原单 Worker 路径下单个 epoll 用不上多核，此结构即为绕开该瓶颈。
- 心跳：`PING_INTERVAL_NS = 10s`，`PONG_TIMEOUT_NS = 5s`（5s 无 pong 判定连接死）。
- scheme：`ws://` / `wss://`（TLS）。

---

## 6. gRPC（`engine/grpc.zig`）

HTTP/2 帧层之上的 gRPC 语义：

- 复用 HTTP/2 多路复用与 HPACK（`proto/hpack.zig`）；**5 字节 Envelope** 编码：压缩标志 + 4 字节大端长度 + 消息体。
- **`proto/protobuf.zig`** —— 纯 Zig Protobuf 编解码：`WireType`（varint/fixed64/…）与 gRPC 帧序列化，不依赖 protoc。
- **多线程模型**：与 WebSocket 共用 `WsGrpcThreadCtx` 多线程池，每线程独立 `runGrpcEngine` 实例。
- scheme：`grpc://` / `grpcs://`（TLS）。

---

## 7. 地址与传输公共层

- **`proto/address.zig`** —— IPv4 / IPv6 双栈解析器：`arpa/inet` + `netdb`，支持 `[::1]` 字面量、DNS 双栈
  解析、`sockaddr_storage` + 真实 `socklen_t`。全引擎（H1/H2/H3/WS/gRPC + capacity/chaos）统一使用，`-6`/`-4` 控制地址族偏好。
- **`proto/http_request.zig`** —— HTTP 请求/响应读取（控制面/编排侧）。旧实现"单次 recv 当收齐"在高负载
  分片送达时随机解析失败、>8KB 提交体不可用；本模块循环读到 header 完整（`\r\n\r\n`），再按 `Content-Length` 补齐 body。
- **`engine/csys.zig`** —— C 系统调用/常量薄封装。

---

## 8. 引擎选型路由

`scenarios/runner.zig` 根据 `Config` 的协议（显式 `-p`/`--hN`/`--ws`/`--grpc`，或从 scheme/端口 auto 推断）
路由到对应引擎主循环：

- **H1/H2/H3** → `engine/worker.zig`：`threads` 个 Worker 线程，每线程独立 epoll + per-协议连接数组 +
  原子进度计数器 + 可选直方图快照槽（3 槽轮转 + seq 校验）。
- **WS/gRPC** → `runWsGrpcMultiThreaded`：`threads` 个 `WsGrpcThreadCtx` 线程池，每线程独立
  `runWebSocketEngine`/`runGrpcEngine` 实例 + 独立 epoll + 连接子集，控制线程 50ms 轮询检查信号。最后聚合各线程 `WorkerMetrics`。

详见 [场景编排](05-scenarios.md) §0 与 [引擎内部机制](19-engine-internals.md) §1。
