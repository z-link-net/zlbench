# zlbench: 高性能 HTTP/1.1、HTTP/2、HTTP/3 统一网络压测工具

`zlbench` 是 `z-link-net` 生态下的独立纯 Zig 极速全协议压测工具，旨在提供平替 `wrk`（HTTP/1.1）、`h2load`（HTTP/2）并彻底突破 Python `aioquic` 性能瓶颈的 HTTP/3 原生压测能力。

---

## 核心特性

- **三协议原生统一**：支持 HTTP/1.1、HTTP/2（流多路复用）与 HTTP/3（QUIC + TLS 1.3 + QPACK）。
- **极速零开销架构**：基于 Linux 原生非阻塞 `epoll` 事件驱动与 Shared-Nothing 多线程模型，热路径零堆分配。
- **单文件独立分发**：编译产物为单个自包含二进制，静态打包 QUIC 引擎，一键 `scp` 至压机即可运行，零 Python 依赖。
- **分布式多 IP 绑定**：原生支持 `--bind <ip>` 选项，无缝适配多网卡与 6-IP 别名发压集群。
- **高精度度量**：内置微秒级对数分级 HDR 延迟直方图（P50/P75/P90/P99/P99.9/Max）、QPS、状态码与握手耗时统计。

---

## 快速上手

### 编译
```bash
# 调试构建
zig build

# 高性能发布构建 (推荐发压机使用)
zig build -Doptimize=ReleaseFast
```

### 命令选项
```text
Usage: zlbench [options] <url>

Options:
  -c, --connections <int>    Total concurrent connections (default: 100)
  -s, --streams <int>        Concurrent streams per connection (H2 & H3, default: 1)
  -t, --threads <int>        Number of worker threads (default: CPU cores)
  -d, --duration <time>      Benchmark duration, e.g. 10s, 30s, 2m (default: 10s)
  -b, --bind <ip>            Source IPv4 address to bind (for multi-IP routing)
  -p, --proto <h1|h2|h3>     Explicit protocol (default: auto from scheme/port)
      --h1                   Shorthand for --proto h1
      --h2                   Shorthand for --proto h2
      --h3                   Shorthand for --proto h3
  -r, --rate <int>           Rate limit in QPS (0 = unlimited / full blast)
      --latency              Print detailed percentile latency table
      --json                 Output machine-readable JSON metrics report
  -h, --help                 Display this help message
```

### 压测示例
```bash
# HTTP/1.1 高并发压测 (对标 wrk)
./zig-out/bin/zlbench -c 1000 -t 4 -d 30s http://192.168.2.148:8080/

# HTTP/2 多路复用压测 (对标 h2load)
./zig-out/bin/zlbench -c 500 -s 20 -t 4 -d 30s --h2 https://192.168.2.148:8443/

# HTTP/3 + TLS 1.3 极速压测 (绑定源 IP 打流)
./zig-out/bin/zlbench -c 1000 -s 50 -t 4 -d 30s --bind 192.168.2.31 --h3 https://192.168.2.148:8443/
```
