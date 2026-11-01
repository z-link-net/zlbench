# 19 · 引擎内部机制深度解析

> 本文面向需要理解或修改引擎层实现的开发者，描述 `src/engine/` 各模块的内部数据结构、
> 状态机流转与热路径设计。模块概览见 [架构总览](01-architecture.md) §3，
> 协议选型与路由见 [协议引擎](04-protocols.md)。

---

## 1. Worker 线程模型（`engine/worker.zig`）

### 1.1 结构

```
┌─────────────────────────────────────────────────┐
│ 控制线程（main / scenario）                      │
│   ├─ 创建 N 个 Worker（N = min(--threads, CPU)） │
│   ├─ 周期采样（SampleHook → timeseries/saturation）│
│   └─ 信号收尾（signals.zig 在 tick 点收尾）       │
├─────────────────────────────────────────────────┤
│ Worker-0           Worker-1         ... Worker-N │
│  epoll_fd          epoll_fd          epoll_fd    │
│  http1_conns[]     http1_conns[]     ...         │
│  http2_conns[]     http2_conns[]                  │
│  http3_conns[]     http3_conns[]                  │
│  ssl_ctx           ssl_ctx                        │
│  progress_*（原子） progress_*                   │
│  snapshot 槽        snapshot 槽                   │
└─────────────────────────────────────────────────┘
```

### 1.2 连接分配

每个 Worker 分到 `connections / threads` 向上取整条连接（余数分给前几个 Worker）。
连接数组按协议在 `Worker.init` 一次性分配，运行期不增不删。

### 1.3 进度发布节流

`progress_completed/errors/bytes` 是 `std.atomic.Value(u64)`，控制线程在采样窗口内
读取做差量。发布节流（`last_publish_ns`）：≥20ms 才发一次，避免空转时每轮 epoll_wait
都做 3 次原子写。收尾时强制 flush（保证最终读数不丢）。

### 1.4 直方图快照

每个 Worker 持有 `?*HistogramSnapshot`（3 槽轮转 + seq 校验）。控制线程读取时：
1. 读 `seq`（偶数 = 稳定发布态）
2. 整块 memcpy ~12KB
3. 再读 `seq` 确认未变（奇数 = 写到一半，重读）

`intervalFrom(cur, prev)` 逐桶饱和相减得到区间分布。首个区间以空基线计算。

> 只有存在采样回调（`SampleHook`）时才分配快照槽（`3 × 12KB × workers`）。
> 没有回调的普通压测路径完全不受影响，`snapshot` 保持 null。

### 1.5 WS/gRPC 多线程路径

WS/gRPC 不走 `engine/worker.zig`，而是走独立的 `runWsGrpcMultiThreaded` 路径：

```
┌─────────────────────────────────────────────────┐
│ 控制线程（main / scenario）                      │
│   ├─ 创建 N 个 WsGrpcThreadCtx（N = min(threads, conns)）│
│   ├─ 50ms 轮询粒度检查超时与信号（比 H1/H2/H3 更细）   │
│   ├─ 信号/超时 → stop_flag.store(true) → 全部线程收尾 │
│   └─ 聚合各线程 WorkerMetrics                      │
├─────────────────────────────────────────────────┤
│ WsGrpcThreadCtx-0   WsGrpcThreadCtx-1   ...     │
│  stop_flag           stop_flag                   │
│  assigned_conns      assigned_conns              │
│  wm (WorkerMetrics)  wm                          │
│  → runWebSocketEngine / runGrpcEngine            │
│    (独立 epoll + 连接子集)                          │
└─────────────────────────────────────────────────┘
```

与 H1/H2/H3 路径的关键差异：
- **无 `SampleHook` 回调**：不支持区间采样，soak 场景会补一个覆盖整轮的样本。
- **50ms 轮询粒度**：比 H1/H2/H3 的信号检查更细，确保 Ctrl+C 即时中断。
- **引擎失败不静默归零**：TLS/结构性错误会打出根因（`[ws worker] engine aborted: ...`），
  否则 run 只会显示 "zero_requests_sent" 之类的笼统原因。

---

## 2. HTTP/1.1 引擎（`engine/http1.zig` + `engine/http1/`）

### 2.1 连接状态机

```
idle → connecting_tcp → tls_handshaking → sending_request
                                              ↓
                                         reading_response
                                          ↓        ↓
                                     (keepalive)  (close)
                                         ↑          ↓
                                     idle  ←──  backoff → closed
```

- `server_requested_close`：服务端 `Connection: close` 后置位，本连接不再发新请求，
  当前在飞请求完成后进 backoff 重连。
- `interim_1xx`：100 Continue 等中间响应，跳过头块继续解析后续响应。

### 2.2 Pipeline 与请求-响应配对

`-P/--pipeline` 控制每连接在飞请求数。`request_samples` 是 FIFO 环：

```
sample_head → [slot0][slot1][slot2]...[slotN-1]
                    ↑ sample_head 取模写入/读出
```

每个 `RequestSample` 记录 `start_ns` 和 `measured`（是否在测量窗口内）。
配对规则：
- 提交请求 → `sample_head` 位置写 `start_ns`，`sample_count++`
- 收到响应 → `sample_head` 位置读 `start_ns`，计算延迟 → `sample_count--`

### 2.3 响应解析（`http1/response.zig`）

三种 body 模式：
- `BodyMode.headers`：还在解析响应头（状态行 + headers）
- `BodyMode.fixed`：Content-Length 明确，按剩余字节收
- `BodyMode.chunked`：Transfer-Encoding: chunked，逐 chunk 收

特殊响应码：
- `204/304/HEAD`：`no_body = true`，头块解析完成即完成响应
- `1xx`：`interim_1xx = true`，跳过当前头块继续等待最终响应

### 2.4 接收缓冲

`recv_buf` 堆上按需增长（8KB 起 / 64KB 封顶）。曾内联 64KB 数组导致 `-c 2000` 下
VmRSS 135MB（每连接常驻 64KB），改为按需分配后显著降低内存。

---

## 3. HTTP/2 引擎（`engine/http2.zig` + `engine/http2/`）

### 3.1 连接状态机

```
idle → connecting_tcp → tls_handshaking → sending_preface → active
                                                              ↓
                                                        backoff → closed
```

`active` 状态下持续发送/接收多路复用流。

### 3.2 流槽位（`http2/slots.zig`）

每连接 `max_streams` 个 `StreamSlot`：

```zig
StreamSlot = struct {
    stream_id: u32,
    state: StreamState,  // idle, open, half_closed_local, half_closed_remote, closed
    start_ns: u64,       // 请求发出时间
    measured: bool,      // 是否在测量窗口
    response_status: u16,
    response_done: bool,
};
```

`canOpenStream` 集中 RFC 7540 §5.1.1 三条 fail-closed 判据：
1. 流 ID 上限（`next_stream_id` 不溢出）
2. 并发流上限（`active_stream_count < max_streams`）
3. HEADERS 帧缓冲容量（`pending_hdr_len` 不溢出）

### 3.3 流控（`http2/flow.zig`）

连接级 + 流级"已消费未回报"计数：
- 每收一个 DATA 帧，`conn_wu_pending += data_len`
- 攒到阈值（`conn_wu_pending >= srv_conn_window / 4`）才发一个 WINDOW_UPDATE 帧
- 避免每收一个 DATA 就回一帧，吃光发送带宽

### 3.4 帧解码（`http2/frames.zig`）

收帧侧唯一指标出口是 `completeStream`：
- SETTINGS/HEADERS/DATA/GOAWAY 分派
- GOAWAY 后停止开新流但不算错误
- 跨帧头块拼接（`pending_hdr_buf`，16KB，RFC 7540 §6.10）

---

## 4. HTTP/3 引擎（`engine/http3.zig` + `engine/http3/`）【实验性】

### 4.1 QUIC 连接装配（`http3/quic_setup.zig`）

只在建链期跑一次：
1. ngtcp2 回调表组装（`callconv(.c)` 函数指针表）
2. 连接对象创建（`ngtcp2_conn_client_new`）
3. 传输参数宣告（initial_max_streams_data 等）
4. 按 RFC 9114 §6.2 打开控制流（stream ID 0）与 QPACK 单向流（stream ID 7）

### 4.2 回调（`http3/callbacks.zig`）

通过 `user_data` 取回 `*Http3Conn`：
- `recvStreamDataCallback`：收数据 → 路由到 parser
- `encryptCallback` / `decryptCallback`：QUIC 包加解密
- `hpMaskCallback`：头部保护掩码
- `randCallback`：连接 ID 随机化
- `getNewConnectionIdCallback`：连接 ID 维护

### 4.3 H3 响应解析（`http3/parser.zig`）

不引用 Http3Conn 成员，只依赖 std 与 qpack：
- QPACK 头部块解码（静态表 + 动态表 `qpack_dyn.zig`）
- trailers / Content-Length / 204·304 语义校验
- 响应体边界判定

### 4.4 QPACK 动态表（`proto/qpack_dyn.zig`）

RFC 9204 §2-4 的最小但正确的动态表支持——客户端解码方向：

| 指令 | 实现 |
|:---|:---|
| Insert With Name Reference | ✅ 静态表名引用 + 字面值插入 |
| Insert With Literal Name | ✅ 字面名 + 字面值插入 |
| Set Dynamic Table Capacity | ✅ 容量调整 + LRU 驱逐 |
| Duplicate | ✅ 复制现有条目 |
| Indexed Field Line (Dynamic) | ✅ 10xxxxxx |
| Literal with Name Ref (Dynamic) | ✅ 0100xxxx |

**不实现**：客户端编码方向动态插入（请求头仍用静态表）、decoder stream 的 Section Ack / Stream Cancel。

RIC（Required Insert Count）/ KIC（Known Insert Count）同步：
- 响应头块首字节带 RIC，客户端必须确保 KIC ≥ RIC 才能解码
- encoder stream 异步插入，KIC 在收到插入指令后递增

---

## 5. WebSocket 引擎（`engine/websocket.zig`）

### 5.1 连接状态机

```
DISCONNECTED → CONNECTING_TCP → HANDSHAKING_TLS → HANDSHAKING_WS → OPEN
                                                                    ↓
                                                              CLOSING → CLOSED
                                                                    ↑
                                                              BACKOFF
```

### 5.2 握手

1. TCP 连接 → TLS 握手（wss://）
2. 发送 HTTP Upgrade 请求（`Sec-WebSocket-Key`）
3. 验证 `Sec-WebSocket-Accept`（SHA1(key + magic) → Base64）
4. 进入 OPEN 状态

### 5.3 帧编解码（`proto/websocket_frame.zig`）

- Opcode：continuation / text / binary / close / ping / pong
- 客户端掩码：每帧 4 字节随机掩码 XOR
- 帧长度：7bit / 7+16bit / 7+64bit 三种模式
- 分片：FIN=0 的 continuation 帧

### 5.4 心跳

- `PING_INTERVAL_NS = 10s`：每 10s 发 ping
- `PONG_TIMEOUT_NS = 5s`：5s 无 pong 判定连接死

---

## 6. gRPC 引擎（`engine/grpc.zig`）

### 6.1 帧层

复用 HTTP/2 多路复用 + HPACK。gRPC 在 HTTP/2 之上增加：
- 5 字节 Envelope：1 字节压缩标志 + 4 字节大端长度 + 消息体
- `Content-Type: application/grpc`（或 `+proto`）
- HTTP/2 :path = `/<package>.<service>/<method>`
- Trailers：`grpc-status` / `grpc-message` 在 trailers 中返回

### 6.2 Protobuf 编解码（`proto/protobuf.zig`）

纯 Zig 实现，零外部 protoc 依赖：
- WireType：varint / fixed64 / length-delimited / fixed32
- `encodeVarint` / `decodeVarint`：可变长度整数编解码
- `encodeField` / `decodeField`：字段级编解码
- gRPC 帧序列化：`serializeGrpcFrame(compressed, msg_bytes) → []u8`

---

## 7. 共用连接原语（`engine/conn_fsm.zig`）

### 7.1 comptime 特化

```zig
pub fn maintain(comptime Conn: type, conn: *Conn, now: u64, ...) void {
    // 编译期展开为各协议的内联代码，零运行时间接调用
}
```

字段名即契约：
- `fd / state / id / host / bind_ip / target_addr / target_addr_len`
- `ssl / ssl_ctx / hs_start_ns / hs_done`
- `reconnect_attempts / next_retry_ns / last_activity_ns`

### 7.2 指数退避

```zig
fn backoffDelayNs(attempts: u32) u64 {
    const base = 100_000_000; // 100ms
    const max = 10_000_000_000; // 10s
    const exp = @min(attempts, 10);
    return @min(base << @intCast(exp), max);
}
```

### 7.3 接收缓冲增长

```zig
fn growBuf(buf: []u8, alloc: std.mem.Allocator) ![]u8 {
    const new_cap = @min(buf.len * 2, 65536); // 8KB 起，64KB 封顶
    const new = try alloc.realloc(buf, new_cap);
    return new;
}
```

### 7.4 有意不抽的两处

1. **`maintain` 的 expecting 谓词**：H1 看 `in_flight`、H2 看 `active_stream_count`、
   H3 看 `handshaking/active`，状态机拓扑不同。
2. **in-flight 记账**：H1 是 FIFO 环（`sample_head` 取模），H2/H3 是流槽位数组扫描。
   强行统一反而更难审阅。

---

## 8. 地址解析（`proto/address.zig`）

### 8.1 双栈解析

```zig
pub fn resolveHostDualStack(allocator, host, prefer_ipv6) !ResolvedHost {
    // 1. 先试 inet_pton（字面量 IPv4/IPv6）
    // 2. 失败则 getaddrinfo（DNS，AI_V4MAPPED | AI_ADDRCONFIG）
    // 3. 按 prefer_ipv6 优先选 IPv6/IPv4
}
```

返回 `ResolvedHost`：
```zig
ResolvedHost = struct {
    ip: []const u8,     // 文本形式 IP
    family: enum { ipv4, ipv6 },
};
```

### 8.2 sockaddr_storage 统一

全引擎（H1/H2/H3/WS/gRPC + capacity/chaos）统一使用 `sockaddr_storage` + 真实 `socklen_t`，
而非各自定义 `sockaddr_in` / `sockaddr_in6`，确保 IPv6 兼容性。

---

## 相关页面

- 协议选型与路由 → [协议引擎](04-protocols.md)
- 场景编排（引擎被谁调用） → [场景编排](05-scenarios.md)
- 度量统计（引擎如何报指标） → [度量与测量严谨性](07-metrics-measurement.md)
- 扩展/二次开发 → [开发、构建与测试](18-development-testing.md)
- 代码约定与 FutexMutex 实现 → [代码约定与贡献指南](23-code-conventions.md)
