# 10 · Web 控制台与 CI/CD 门禁集成

`zlbench ui` 在单个二进制里起一个 HTTP 服务：既是 Web 控制台，也是 CI 门禁用的 REST API。
门禁结果用 HTTP 状态码表达，SLA 达标返回 200，违规返回 412，调用方按 412 中断流水线。

## 1. Web 控制台（`zlbench ui`）

```bash
./zig-out/bin/zlbench ui --port 8091                                  # 默认只监听 127.0.0.1
ZLBENCH_API_TOKEN=<token> ./zig-out/bin/zlbench ui --port 8091 --host 0.0.0.0   # 跨机（必须带令牌，否则拒绝启动）
```

- 页面可在线下发与终止压测、查看实时指标和日志，波形用 Canvas 绘制。
- 静态资源（`/`、`/assets/*`、`/styles.css`、`/js/*`）优先从文件系统读取，取到即用新版本；
  读取失败回退编译期嵌入版本。
- 前端源码在 `src/webui/assets/index.html` + `styles.css` + `js/*.js`（ES Modules），
  嵌入副本由 `webui/static.zig` 的 `@embedFile` 生成，只有这一份手写页面。页面用相对路径
  引用资源，IDE 与子路径预览也能加载。分层见 [架构总览](01-architecture.md) §4。

### HTTP 端点（`webui/routes.zig`）

| 路径 | 方法 | 作用 |
|:---|:---|:---|
| `/` `/index.html` | GET/HEAD | SPA 首页 |
| `/assets/*` | GET | 静态资源（CSS/JS/图片，支持热更新） |
| `/api/status` | GET | 当前状态 JSON |
| `/api/scenarios` | GET | TOML 里的长稳与 SLA 预设 |
| `/api/cluster` `/api/cluster/nodes` | GET | 集群节点列表（供前端渲染节点选择） |
| `/api/v1/jobs` `/api/jobs` | GET | 作业列表（序列化失败显式 500，不静默回 0 字节） |
| `/api/v1/jobs/{id}` | GET | 作业详情；含 `summary_md` / `report_html` / `metrics` 子路径 |
| `/api/export*` `/metrics` | GET | 指标导出 / Prometheus 抓取 |
| `/ws/realtime` | WS | WebSocket 实时推送（P2-12） |
| `/api/v1/benchmark` `/api/benchmark` | POST | 阻塞式同步门禁：SLA PASS=200 / FAIL=412 |
| `/api/v1/jobs` `/api/jobs` `/api/start` | POST | 异步 Job 提交 |
| `/api/v1/jobs/{id}/rerun` | POST | 用保存的配置重跑，分配新 job_id |
| `/api/v1/jobs/import` | POST | 导入 CLI 文本日志生成历史记录 |
| `/api/cluster/preflight` | POST | 分布式端点预检（失败返回 409 与逐端点原因） |
| `/api/stop` | POST | 请求停止当前任务 |

- 鉴权：所有 POST 写操作端点与敏感 GET（`/api/*`、`/metrics`、`/ws/realtime`、`/api/jobs/import`）
  走 `authorized()` 校验（`ZLBENCH_API_TOKEN` + `Bearer` / `X-API-Token`，常量时间比较），未通过返回 401。
  未设令牌时非回环绑定 fail-closed 拒绝启动（退出码 2，仅 `ZLBENCH_INSECURE_UNAUTH_BIND=1` 旁路）。
  另校验 Host（403）、POST 同源（403）与 JSON Content-Type（415）。见 [安全姿态](09-security.md)。
- `/api/v1/benchmark` 在压测时长内保持连接，实现上用 `Thread.spawn` 放到工作线程，
  不占用 accept 线程，否则其余请求会被一起挂住。

## 2. 作业模型（`webui/jobs.zig` + `job_store.zig`）

- 状态机在内存面板维护，`ZLBENCH_JOB_STORE` 指定 JSONL 落盘路径。
- 提交返回 `job_id` 与 `poll_url`（`/api/v1/jobs/{id}`），异步轮询取结果。
- 重启或崩溃恢复时从落盘 JSONL 回放；非终态记录落成 FAILED。
- 同一时刻只允许一个压测作业，已有作业在跑时提交返回 429。
- `ZLBENCH_MAX_CONCURRENT`（默认 64）限制并发客户端连接数，超过直接回 429。

## 3. cURL 门禁

原 `ci/curl_perf_gate.sh` 已随 `ci/` 目录移除，流水线直接调用 REST 端点：

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST "$ZLBENCH_HOST/api/v1/benchmark" \
  -H 'Content-Type: application/json' \
  -d '{"project":"payment-service","url":"http://192.168.2.148:8080/pay","concurrency":2000,"duration_s":10,"sla_p99_ms":20}'
```

P99 超过上限或 QPS 不达标时，zlbench 返回 412，调用方据此中断流水线。

## 4. GitHub Actions 示例

在项目里建 `.github/workflows/perf-gate.yml`：

```yaml
name: Performance SLA Gate
on: [pull_request]
jobs:
  zlbench-gate:
    runs-on: ubuntu-latest
    steps:
      - name: Trigger ZLBench Performance Gate
        run: |
          RESP=$(curl -s -w "\n%{http_code}" -X POST http://<zlbench-host>:8091/api/v1/benchmark \
            -H "Content-Type: application/json" \
            -d '{
              "project": "${{ github.repository }}",
              "url": "http://<sut>:8080/",
              "concurrency": 2000,
              "duration_s": 10,
              "sla_p99_ms": 20
            }')
          [ "$(echo "$RESP" | tail -n1)" = "200" ] || { echo "SLA Gate Failed"; exit 1; }
```

配了 `ZLBENCH_API_TOKEN` 时，POST 需带 `-H "Authorization: Bearer <token>"`。

## 5. GitLab CI 示例

```yaml
performance-gate:
  stage: test
  image: curlimages/curl:latest
  script:
    - |
      curl -f -s -X POST http://<zlbench-host>:8091/api/v1/benchmark \
        -H "Content-Type: application/json" \
        -d '{
          "project": "'"$CI_PROJECT_NAME"'",
          "url": "http://<sut>:8080/",
          "concurrency": 1000,
          "duration_s": 10,
          "sla_p99_ms": 20
        }'
```

`curl -f` 在 4xx 时非零退出，412 违规同样被拦。

## 6. 阻塞式与异步式

| 模式 | 端点 | 适用场景 |
|:---|:---|:---|
| 同步阻塞 | `POST /api/v1/benchmark` | CI 一步判完：压测在专用线程内跑完才返回，200/412 决定门禁 |
| 异步作业 | `POST /api/v1/jobs` → 轮询 `/api/v1/jobs/{id}` | 长场景（soak/ladder）、WebUI 面板、需中途查状态或终止 |

## 7. 被测服务接入 Profile（`plugins/`，文档）

| Profile | 内容 |
|:---|:---|
| `nginx/` | nginx 反代/Web 压测配置模板与调优（worker、epoll、rlimit） |
| `envoy/` | Envoy 压测配置与验证钩子 |
| `generic_http/` | 任意 HTTP/1.1/2/3 微服务（Go/Rust/Java/Python/Node/C++）经 REST API 接入 CI |
| `zlstack/` | AF_XDP / DPDK 内核旁路栈诊断（RSS 分布、XSK UMEM 水位、UDS 控制面） |

## 8. 本仓库自身的 CI（`.github/workflows/ci.yml`）

并行检出 zlcore / zlquic / zlstack-abi，装 nginx 与 OpenSSL 等依赖，构建后跑
`zig build test` 与 `scripts/` 下的 CLI/集成/安全/导出器/发布冒烟门禁。
Zig `0.16.0` + OpenSSL 3.x。
