# zlbench: 高性能 HTTP/1.1、HTTP/2、HTTP/3 统一网络压测工具

`zlbench` 是 `z-link-net` 生态下的独立纯 Zig 极速全协议压测工具，旨在提供平替 `wrk`（HTTP/1.1）、`h2load`（HTTP/2）并彻底突破 Python `aioquic` 性能瓶颈的 HTTP/3 原生压测能力。

---

## 核心特性

- **三协议原生统一**：支持 HTTP/1.1、HTTP/2（流多路复用）与 HTTP/3（QUIC + TLS 1.3 + QPACK）。
- **极速零开销架构**：基于 Linux 原生非阻塞 `epoll` 事件驱动与 Shared-Nothing 多线程模型，热路径零堆分配。
- **协议正确性**：H1 正确处理 1xx/204/304/HEAD 无 body 响应与 chunked trailers；H2 遵循发送侧流控与 MAX_FRAME_SIZE 分帧、优雅处理 GOAWAY；H3 支持 QUIC Retry 密钥重派生、大 body 跨包发送与动态握手缓冲。
- **分布式多 IP 绑定**：原生支持 `--bind <ip>` 选项（可逗号分隔多 IP 轮转），无缝适配多网卡与 6-IP 别名发压集群。
- **DNS 支持**：目标可为主机名（getaddrinfo 解析 IPv4），也可为 IP 字面量。
- **限速与预热**：`--rate` 令牌桶限速（QPS 在各 Worker 间均分并相位错峰，1s 突发上限）；`--warmup` 预热阶段建立连接并握手稳定后正式计时，避免握手拉低 QPS。
- **稳健性度量**：连接级 `--timeout` 静默超时检测与指数退避重连（防服务端不可用时重连风暴）；H2 主动回 `PING ACK`/`WINDOW_UPDATE`（大响应体流控回扩）；H3 密钥轮转（长稳 Soak 不崩）。
- **延迟直方图**：内置固定分段延迟直方图（100μs~10ms 步长 100μs，10ms~1s 步长 1ms，1s~30s 步长 150ms，覆盖 1μs~60s），输出 P50/P75/P90/P99/P99.9/Max、QPS、状态码与握手耗时。CO 修正（等待+服务时间）独立输出。注：非 HdrHistogram，百分位精度受桶宽限制。
- **fail-closed 校验**：请求守恒/计数守恒/状态码与延迟样本匹配全部强制校验，任一违背即 `exit 2`；`--tolerate-errors` 可放宽（仅忽略非 2xx 与传输错误，守恒检查保留）。

---

## 快速上手

### 编译依赖

- **Zig 0.16.0**。
- **ngtcp2**（QUIC 传输库，静态链接，默认查找 `<prefix>/lib/libngtcp2.a`）。
- **OpenSSL**（动态链接，系统自带 `libssl.so.3`/`libcrypto.so.3`）。
- 依赖同仓库相邻项目：`../zlcore`、`../zlquic`（以及其传递依赖 `../zlstack-abi`）。

### 编译
```bash
# 调试构建
zig build

# 高性能发布构建 (推荐发压机使用)
zig build -Doptimize=ReleaseFast
```

ngtcp2 安装前缀与链接方式可配置（去除硬编码 `/usr/local`）：

```bash
# 自定义安装前缀（默认 /usr/local）
zig build -Dngtcp2-prefix=/opt/ngtcp2

# 显式指定库文件（.a 或 .so）
zig build -Dngtcp2-lib=/path/to/libngtcp2.a

# 改用 linkSystemLibrary 搜索系统库（如发行版 libngtcp2-dev）
zig build -Dstatic-ngtcp2=false -Dngtcp2-prefix=/usr
```

### 命令选项
```text
Usage: zlbench [options] <url>

Options:
  -c, --connections <int>    Total concurrent connections (default: 100)
  -s, --streams <int>        Concurrent streams per connection (H2 & H3, default: 1)
  -P, --pipeline <int>       Pipelined in-flight requests per conn (H1, default: 1)
  -t, --threads <int>        Number of worker threads (default: CPU cores)
  -d, --duration <time>      Benchmark duration, e.g. 10s, 30s, 2m, 1h (default: 10s)
      --warmup <time>       Warmup duration before timed measurement (default: 0)
      --timeout <time>      Per-connection inactivity timeout (default: 10s)
  -b, --bind <ip>            Source IPv4 address to bind (for multi-IP routing)
      --cpu-offset <int>     Starting CPU core ID for worker affinity (default: 0)
  -H, --header <string>      Custom header (e.g. "Authorization: Bearer ...")
  -X, --method <METHOD>      HTTP method, e.g. GET, POST, PUT (default: GET)
      --data, --body <str>   HTTP request payload body (defaults method to POST)
  -p, --proto <h1|h2|h3>     Explicit protocol (default: auto from scheme/port)
      --h1                   Shorthand for --proto h1
      --h2                   Shorthand for --proto h2
      --h3                   Shorthand for --proto h3
  -r, --rate <int>           Rate limit in QPS, token-bucket shared across workers (0 = unlimited / full blast)
      --latency              Print detailed percentile latency table
      --tolerate-errors      Keep counting but relax fail-closed gating
                            (ignore non-2xx statuses and transport errors)
      --json                 Output machine-readable JSON metrics report
  -h, --help                 Display this help message
```

### 时间格式
`--duration` / `--warmup` / `--timeout` 接受带后缀的时间：`500us`、`10ms`、`30s`（默认秒）、`2m`、`1h`、`1d`，或纯数字按秒。

### 压测示例
```bash
# HTTP/1.1 高并发压测 (对标 wrk)
./zig-out/bin/zlbench -c 1000 -t 4 -d 30s http://192.168.2.148:8080/

# HTTP/2 多路复用压测 (对标 h2load；https 默认自动选 h2)
./zig-out/bin/zlbench -c 500 -s 20 -t 4 -d 30s https://bench.example.com/

# HTTP/3 + TLS 1.3 极速压测 (绑定源 IP 打流，需显式 --h3)
./zig-out/bin/zlbench -c 1000 -s 50 -t 4 -d 30s --bind 192.168.2.31 --h3 https://192.168.2.148:8443/

# 限速 + 预热 + 超时：精确控制 QPS 并排除握手干扰
./zig-out/bin/zlbench -c 500 -t 4 -r 10000 --warmup 5s --timeout 5s -d 60s --h2 https://192.168.2.148:8443/
```

## 协议与边界说明

- **协议自动选择**：`http://` 默认 H1；`https://` 默认 H2（主流兼容）。HTTP/3 必须显式 `--h3`。
- **目标地址**：支持 IPv4 字面量与主机名（DNS）；仅 IPv4（`AF_INET`），IPv6 尚未支持。
- **TLS**：HTTPS 场景会发送 SNI；出于压测目的证书不校验（`SSL_VERIFY_NONE`），连接级 TLS 1.3 会话缓存开启。
- **请求体**：H1/H2/H3 均支持任意大小 `--data`（H2 按 MAX_FRAME_SIZE 与流控分帧，H3 跨 QUIC 包发送）。
- **统计口径**：`qps = completed / duration`；`requests_sent` 计入测量窗口内成功派发的请求；窗口截止时的在途请求计为 `aborted_at_stop` 不计入延迟。所有计数守恒关系由内部不变量强制校验。

## 测试与 CI

### 单元测试
```bash
zig build test            # 60+ 单元测试：协议解析、分帧/流控、守恒校验、CLI
```

### CLI 正确性门禁（H1，严格 fail-closed）
```bash
python3 scripts/test_cli_gate.py
# 覆盖：低速率流水线守恒、非 2xx → exit 2、拒连 → exit 2、非法参数 → exit 1
```

### H2/H3 端到端互操作门禁
```bash
zig build -Doptimize=ReleaseFast
bash scripts/test_integration.sh
# H2：真实 nginx (ssl+http2) 互操作（GET + 4KB POST，回归 DATA 分帧/发送侧流控）
# H3：真实 aioquic HTTP/3 服务器互操作（GET + 并发流 + 6KB POST，回归跨包发送/QPACK/Retry）
# 依赖缺失时 SKIP，断言失败则 FAIL（exit 1）
```

> 注：nginx 默认 `keepalive_requests=1000` 会周期性收割 keep-alive 连接并丢弃在途请求，
> 造成与客户端无关的 ~0.1% 失败。互操作门禁在测试 nginx 配置中将其调大以保持基准纯净；
> 生产压测时可按需 `--tolerate-errors` 或自行调整服务端该参数。

### CI
`.github/workflows/ci.yml`（fail-closed）：安装 Zig 0.16.0 → 源码构建 ngtcp2 1.25.0 →
`zig build test` → ReleaseFast → CLI 门禁 → H2/H3 互操作门禁。

