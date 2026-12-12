# plugins/ — 被测服务接入与调优 Profile

本目录是 zlbench 的**被测服务（SUT）接入说明集合**，不是运行时代码插件：

- 目录内只有文档与配置模板，没有 `.so`/注册表/加载器；
- `build.zig`、`src/` 不引用本目录，新增 profile 不需要改代码或重新构建；
- 真正执行压测与 SLA 判定的是 zlbench CLI、REST API 与 WebUI。

## 1. 目录一览

| Profile | 适用对象 | 主要内容 |
|---|---|---|
| [`nginx/`](nginx/) | Nginx（Web Server / 反向代理） | `nginx.conf` 压测调优模板、连接数/keepalive 参数、H1/H2/pipeline 压测命令 |
| [`envoy/`](envoy/) | Envoy Proxy | listener / HTTP Connection Manager 配置、关闭 idle timeout 等优化项、H2 阶梯命令 |
| [`generic_http/`](generic_http/) | 任意 HTTP/1.1、HTTP/2、HTTP/3 服务 | 通过 REST API 接入 CI、cURL 门禁、GitHub Actions / GitLab CI 模板 |
| [`zlstack/`](zlstack/) | zlstack（AF_XDP / DPDK 内核旁路栈） | RSS Toeplitz、XSK UMEM 水位、`xdp_ports`、UDS/SHM 健康诊断清单 |

## 2. 统一接入流程

```
1. 启动 SUT 并按对应 profile 调优
        ↓
2. zlbench doctor / curl 预检（目标可达、fd 上限、版本一致）
        ↓
3. zlbench run / ladder / adaptive / capacity 发压
        ↓
4. 本地看结果，或经 REST API 做 SLA 门禁（200 PASS / 412 FAIL）
        ↓
5. 接入 CI：ci/curl_perf_gate.sh 或 GitHub/GitLab 模板
```

## 3. 三种压测接入方式

### 3.1 本地 CLI

```bash
# 固定并发
./zig-out/bin/zlbench run -c 1000 -d 10s http://<sut>:8080/

# HTTP/2
./zig-out/bin/zlbench run --h2 -c 500 -s 20 http://<sut>:8080/

# 阶梯扫描
./zig-out/bin/zlbench ladder -g 1000,5000,10000,20000 http://<sut>:8080/

# 自动寻找容量拐点（P99 约束）
./zig-out/bin/zlbench adaptive --init-concurrency 500 --sla-p99 15ms http://<sut>:8080/

# 容量验证
./zig-out/bin/zlbench capacity -c 50000 http://<sut>:8080/
```

### 3.2 REST API（同步阻塞，适合 CI 一步判定）

```bash
ZLBENCH_API_TOKEN=<token> ./zig-out/bin/zlbench ui --port 8091 --host 0.0.0.0

curl -s -w '\n%{http_code}\n' -X POST http://<zlbench>:8091/api/v1/benchmark \
  -H 'Content-Type: application/json' \
  -H 'Authorization: Bearer <token>' \
  -d '{
    "project": "my-service",
    "url": "http://<sut>:8080/",
    "concurrency": 1000,
    "duration_s": 10,
    "sla_p99_ms": 20
  }'
# 200 = SLA PASS；412 = SLA FAIL（阻断流水线）
```

长场景（soak / ladder / WebUI 面板）使用异步接口：
`POST /api/v1/jobs` → 轮询 `GET /api/v1/jobs/{id}`。

### 3.3 现成 CI 模板

| 模板 | 用法 |
|---|---|
| [`../ci/curl_perf_gate.sh`](../ci/curl_perf_gate.sh) | `ZLBENCH_HOST=... bash ci/curl_perf_gate.sh <项目> <URL> <并发> <时长s> <P99上限ms>` |
| [`../ci/github-action-perf-gate.yml`](../ci/github-action-perf-gate.yml) | GitHub Actions 性能门禁模板 |
| [`../ci/gitlab-ci-perf-gate.yml`](../ci/gitlab-ci-perf-gate.yml) | GitLab CI 性能门禁模板 |

## 4. 各 Profile 要点

### nginx

- 关键参数：`worker_processes auto`、`worker_connections 65536`、`worker_rlimit_nofile 1048576`、
  `keepalive_requests 100000`、`reuseport`。
- 验证：`zlbench run -c 10000 -d 30s http://<nginx-ip>:8080/`。
- 长连接收链行为由 [`../scripts/test_h1_keepalive_close.sh`](../scripts/test_h1_keepalive_close.sh) 覆盖。

### envoy

- 关键项：`stream_idle_timeout: 0s`、`delayed_close_timeout: 0s`、
  `max_requests_per_connection: 1000000`。
- 验证：`zlbench run --h2 -c 1000 -s 50`、`zlbench ladder -g 2000,5000,10000,20000`。

### generic_http

- 面向 Go / Rust / Java / Python / Node.js / C++ 等任意 HTTP 服务。
- 首选 REST API 接入 CI；返回码即门禁结论，无需解析压测日志。
- 需要鉴权时统一使用 `Authorization: Bearer <token>`。

### zlstack

- 前置：大页（`vm.nr_hugepages`）、`/sys/fs/bpf` 已挂载、网卡队列/RSS 已配置、XDP 已加载。
- zlbench 侧预检：`zlbench doctor -i <iface>`。
- zlstack 侧诊断命令见 zlstack 仓：[`../../zlstack/scripts/diag/README.md`](../../zlstack/scripts/diag/README.md)。

## 5. 压测前检查清单

| 检查项 | 命令 | 期望 |
|---|---|---|
| 发压机 fd 上限 | `ulimit -n` | ≥65536（C10k+ 需 1048576） |
| 发压机环境 | `zlbench doctor` | 无 FAIL |
| 目标可达 | `curl http://<sut>:8080/` | 200 OK |
| 分布式版本一致 | `zlbench version --json` | 各节点 `git_sha` 一致 |
| Agent 模式健康 | `curl http://<agent>:9091/agent/v1/health` | `status=healthy` |

## 6. 新增 Profile 约定

1. 新建 `plugins/<name>/README.md`，并在本文件第 1 节表格登记。
2. 内容至少包含：适用对象、调优/配置模板、预检方法、发压命令、SLA 建议。
3. 命令中的地址一律使用 `<sut>`、`<zlbench>` 等占位符，禁止提交真实内网地址。
4. 不需要修改 `build.zig` 或 `src/`；本目录不参与编译。

## 7. 相关文档

- 详细接入指南：[`../docs/wiki/22-plugins-sut-guide.md`](../docs/wiki/22-plugins-sut-guide.md)
- CI/CD 集成：[`../docs/wiki/10-cicd-integration.md`](../docs/wiki/10-cicd-integration.md)
- zlbench 使用说明：[`../README.md`](../README.md)
