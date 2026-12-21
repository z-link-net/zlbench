# 22 · 被测服务接入 Profile（文档）

`plugins/` 下各被测服务（SUT）的调优与接入方法。任何 HTTP/1.1/2/3 微服务都可以通过
zlbench 的 REST API 接入性能门禁。

## 1. Profile 目录结构

`plugins/` 下四个目录为文档 Profile（非运行时代码插件）：`nginx/`（反代与 Web 压测配置调优）、`envoy/`（Envoy 压测配置）、
`generic_http/`（任意 HTTP 微服务接入）、`zlstack/`（AF_XDP / DPDK 内核旁路栈诊断）。
目录总览、统一接入流程与新增 profile 约定见 [`plugins/README.md`](../../plugins/README.md)。

## 2. nginx 接入

### 2.1 基本配置

```nginx
worker_processes auto;
worker_rlimit_nofile 200000;
events {
    worker_connections 20000;
    use epoll;
    multi_accept on;
}

http {
    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    keepalive_timeout 65;
    keepalive_requests 1000;

    upstream backend {
        server 127.0.0.1:8080;
        keepalive 64;
    }

    server {
        listen 8080;
        location / {
            proxy_pass http://backend;
            proxy_http_version 1.1;
            proxy_set_header Connection "";
        }
    }
}
```

### 2.2 关键参数

| 参数 | 取值 | 原因 |
|:---|:---|:---|
| `worker_processes` | `auto` | 与 CPU 核数一致 |
| `worker_connections` | 20000 | 单 worker 最大连接数 |
| `keepalive_requests` | 1000 | 长连接最大请求数，配合 zlbench Pipeline |
| `worker_rlimit_nofile` | 200000 | 文件描述符上限 |

### 2.3 压测验证

```bash
# HTTP/1.1
./zig-out/bin/zlbench run -c 1000 -d 10s http://127.0.0.1:8080/

# HTTP/2 (需配置 TLS)
./zig-out/bin/zlbench run --h2 -c 500 -s 20 -d 10s https://127.0.0.1:8443/

# Pipeline 压测
./zig-out/bin/zlbench run -c 200 -P 8 -d 10s http://127.0.0.1:8080/

# 阶梯扫描 + SLA 门禁
./zig-out/bin/zlbench ladder -g 1000,5000,10000,20000 http://127.0.0.1:8080/
```

### 2.4 回归脚本

`scripts/test_h1_keepalive_close.sh` 在 `keepalive_requests` 多档取值下验证 HTTP/1.1
keep-alive 收链行为，覆盖 `Connection: close` 未被识别的问题。

## 3. Envoy 接入

### 3.1 配置要点

```yaml
static_resources:
  listeners:
  - address:
      socket_address:
        address: 0.0.0.0
        port_value: 8080
    filter_chains:
    - filters:
      - name: envoy.filters.network.http_connection_manager
        typed_config:
          "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
          stat_prefix: ingress_http
          codec_type: AUTO
          route_config:
            virtual_hosts:
            - name: backend
              domains: ["*"]
              routes:
              - match: { prefix: "/" }
                route: { cluster: backend }
          http_filters:
          - name: envoy.filters.http.router
  clusters:
  - name: backend
    connect_timeout: 0.25s
    type: STRICT_DNS
    lb_policy: ROUND_ROBIN
    load_assignment:
      cluster_name: backend
      endpoints:
      - lb_endpoints:
        - endpoint:
            address:
              socket_address:
                address: 127.0.0.1
                port_value: 9090
```

### 3.2 调优要点

| 项 | 说明 |
|:---|:---|
| 并发流 | Envoy 支持 HTTP/2 多路复用，`-s` 可设大 |
| 连接池 | `max_requests_per_connection` 控制后端连接回收 |
| 超时 | `request_timeout` / `idle_timeout` 应大于压测 `--timeout` |
| 熔断 | Envoy 自带熔断器，压测前确认阈值不被误触 |

### 3.3 压测验证

```bash
# HTTP/2 多路复用
./zig-out/bin/zlbench run --h2 -c 500 -s 50 -d 30s http://127.0.0.1:8080/

# 自适应拐点探测
./zig-out/bin/zlbench adaptive --max-conns 20000 http://127.0.0.1:8080/

# 自带 TLS（需配置证书）
./zig-out/bin/zlbench run --h2 -c 500 -d 10s https://127.0.0.1:8443/ --verify-tls
```

## 4. 任意 HTTP 微服务接入（generic_http）

### 4.1 通过 REST API 接入 CI/CD

```bash
# 1. 启动 zlbench UI（CI 机器）
ZLBENCH_API_TOKEN=<token> ./zig-out/bin/zlbench ui --port 8091 --host 0.0.0.0

# 2. 在 CI 流水线中调用
curl -X POST http://<zlbench-host>:8091/api/v1/benchmark \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer <token>" \
  -d '{
    "project": "my-service",
    "url": "http://<service-host>:8080/",
    "concurrency": 1000,
    "duration_s": 10,
    "sla_p99_ms": 20
  }'

# 3. 根据 HTTP 状态码判定
#   200 = SLA PASS
#   412 = SLA FAIL → 阻断流水线
```

### 4.2 便携式 cURL 门禁

仓库不再附带 `ci/curl_perf_gate.sh`，直接调用同一端点即可：

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST "$ZLBENCH_HOST/api/v1/benchmark" \
  -H 'Content-Type: application/json' \
  -d '{"project":"my-service","url":"http://<service>:8080/","concurrency":1000,"duration_s":10,"sla_p99_ms":20}'
# 200 = PASS；412 = FAIL
```

### 4.3 GitHub Actions 模板

在项目中创建 `.github/workflows/perf-gate.yml`：

```yaml
name: Performance SLA Gate
on: [pull_request]
jobs:
  perf-gate:
    runs-on: ubuntu-latest
    steps:
      - name: ZLBench Performance Gate
        run: |
          RESP=$(curl -s -w "\n%{http_code}" -X POST http://<zlbench>:8091/api/v1/benchmark \
            -H "Content-Type: application/json" \
            -d '{
              "url": "http://<sut>:8080/",
              "concurrency": 1000,
              "duration_s": 10,
              "sla_p99_ms": 20
            }')
          [ "$(echo "$RESP" | tail -n1)" = "200" ] || { echo "SLA Gate Failed"; exit 1; }
```

### 4.4 GitLab CI 模板

```yaml
performance-gate:
  stage: test
  image: curlimages/curl:latest
  script:
    - |
      curl -f -s -X POST http://<zlbench>:8091/api/v1/benchmark \
        -H "Content-Type: application/json" \
        -d '{
          "url": "http://<sut>:8080/",
          "concurrency": 1000,
          "duration_s": 10,
          "sla_p99_ms": 20
        }'
```

## 5. zlstack 接入（AF_XDP / DPDK 内核旁路）

zlstack 是基于 AF_XDP / DPDK 的内核旁路网络栈。压测时发压机走标准 Linux 协议栈
（POSIX backend），被测系统走 zlstack 的内核旁路路径。

### 5.1 前置条件

- 大页：`sysctl -w vm.nr_hugepages=1024`
- BPF 文件系统：`mount -t bpf bpf /sys/fs/bpf`
- NIC 队列/RSS 配置（见 `doctor -i <iface>`）
- XDP 程序加载（由 zlstack 自身完成）

### 5.2 诊断

```bash
# zlbench 侧诊断
./zig-out/bin/zlbench doctor -i ens16f1

# zlstack 侧诊断
# 参考 plugins/zlstack/README.md 的 RSS 分布、XSK UMEM 水位、UDS 控制面诊断
```

### 5.3 压测

```bash
# 标准压测
./zig-out/bin/zlbench run -c 1000 -d 30s http://192.168.2.31:8080/

# 高并发容量验证
./zig-out/bin/zlbench capacity -c 50000 http://192.168.2.31:8080/

# 分布式
./zig-out/bin/zlbench run -D -c 10000 http://192.168.2.31:8080/
```

## 6. 压测前检查清单

| 检查项 | 命令 | 期望 |
|:---|:---|:---|
| 发压机 fd 上限 | `ulimit -n` | ≥65536（C10k+ 需 1048576） |
| 发压机 CPU | `./zig-out/bin/zlbench doctor` | 无 FAIL |
| 目标可达 | `curl http://<target>/` | 200 OK |
| zlbench 版本一致（分布式） | `./zig-out/bin/zlbench version --json` | git_sha 一致 |
| Agent 健康（Agent 模式） | `curl http://<agent>:9091/agent/v1/health` | status=healthy |
| TLS 证书（https） | `--verify-tls` | 证书链有效 |
| 目标白名单 | `ZLBENCH_TARGET_ALLOWLIST` | 包含目标 |

## 相关页面

- 快速上手 → [快速上手](02-quickstart.md)
- CI/CD 门禁集成 → [Web 控制台与 CI/CD 门禁集成](10-cicd-integration.md)
- 环境诊断 → [环境诊断与内核调优](15-doctor-tuning.md)
- 安全口径（目标白名单） → [安全姿态](09-security.md)
- WebUI API 参考 → [WebUI API 参考](21-webui-api.md)
