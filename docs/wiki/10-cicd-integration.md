# 10 · Web 控制台与 CI/CD 门禁集成

zlbench 单二进制内嵌 HTTP 服务（`zlbench ui`）既是实时大屏，也是面向外部项目 CI/CD
的自动化门禁 REST API。SLA 达标返回 **200**，违规返回 **412**（Fail-Closed，阻断 PR）。

---

## 1. Web 控制台（`zlbench ui`）

```bash
./zig-out/bin/zlbench ui --port 8091                                  # 默认只监听 127.0.0.1
ZLBENCH_API_TOKEN=<token> ./zig-out/bin/zlbench ui --port 8091 --host 0.0.0.0   # 跨机（必须带令牌）
```

- 嵌入式**暗黑玻璃拟态 SPA**，60FPS Canvas 实时波形，在线下发/终止压测、指标监控、日志追溯。
- 静态资源（`/`、`/assets/*`、`/styles.css`、`/js/*`）**优先从文件系统热更新读取**，
  失败回退到编译期嵌入版本。页面使用相对路径引用资源，因此 IDE/子路径预览也能加载；
  前端已拆分为 `src/webui/assets/index.html` + `styles.css` + `js/*.js`（ES Modules），
  嵌入副本由 `webui/static.zig` 的 `@embedFile` 生成，不再维护第二份手写 HTML。
- 分层实现见 [架构总览](01-architecture.md) §4。

### HTTP 端点（`webui/routes.zig`）

| 路径 | 方法 | 作用 |
|:---|:---|:---|
| `/` `/index.html` | GET/HEAD | SPA 首页 |
| `/assets/*` | GET | 静态资源（CSS/JS/图片，支持热更新） |
| `/api/status` | GET | 当前状态 JSON |
| `/api/cluster` `/api/cluster/nodes` | GET | 集群节点列表（供前端渲染节点选择） |
| `/api/v1/jobs` `/api/jobs` | GET | 作业列表（序列化失败显式 500，不静默回 0 字节） |
| `/api/v1/jobs/{id}` | GET | 作业详情；含 `summary_md` / `report_html` / `metrics` 子路径 |
| `/api/export*` `/metrics` | GET | 指标导出 / Prometheus 抓取 |
| `/ws/realtime` | WS | WebSocket 实时推送（P2-12） |
| `/api/v1/benchmark` `/api/benchmark` | **POST** | **阻塞式同步门禁**：SLA PASS=200 / FAIL=412 |
| `/api/v1/jobs` `/api/jobs` `/api/start` | **POST** | **异步 Job 提交** |
| `/api/stop` | **POST** | 请求停止当前任务 |

> **鉴权**：所有 POST 写操作端点统一 `authorized()` 校验（`ZLBENCH_API_TOKEN` +
> `Bearer`/`X-API-Token`，常量时间），未过返回 401。绑定非回环却无令牌则拒绝启动。见
> [安全姿态](09-security.md)。
>
> **阻塞式压测移出 accept 线程**：`/api/v1/benchmark` 在压测时长内保持运行，必须
> `Thread.spawn` 到工作线程，否则会阻塞所有其它请求。

---

## 2. 作业模型（`webui/jobs.zig` + `job_store.zig`）

- **状态机**：内存面板 + `ZLBENCH_JOB_STORE` 落盘恢复 + 请求体解析。
- 提交返回 `job_id` 与 `poll_url`（`/api/v1/jobs/{id}`），异步轮询取结果。
- 重启/崩溃自愈后从落盘 JSONL 回放恢复历史；非终态落成为 FAILED。
- 并发上限 `ZLBENCH_MAX_CONCURRENT`（默认 64）。

---

## 3. 便携式 cURL 门禁（`ci/curl_perf_gate.sh`）

任何项目可一行接入 fail-closed 门禁：

```bash
# 语法: bash ci/curl_perf_gate.sh <项目名> <目标URL> <并发数> <时长s> <P99上限ms>
ZLBENCH_HOST="http://192.168.2.149:8091" bash ci/curl_perf_gate.sh \
  payment-service http://192.168.2.148:8080/pay 2000 10 20
```

> P99 > 20ms 或 QPS 不达标 → zlbench 返回 412 → 脚本退出码 2 → 中断流水线。

---

## 4. GitHub Actions 模板（`ci/github-action-perf-gate.yml`）

在任意项目建 `.github/workflows/perf-gate.yml`：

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

---

## 5. GitLab CI 模板（`ci/gitlab-ci-perf-gate.yml`）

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

> `curl -f` 在 4xx 时非零退出 → 阻断流水线（412 违规同样被拦）。

---

## 6. 阻塞式 vs 异步式

| 模式 | 端点 | 适用 |
|:---|:---|:---|
| **同步阻塞** | `POST /api/v1/benchmark` | CI 一步到位：跑完即判，200/412 决定门禁。压测在专用线程内跑完才返回 |
| **异步作业** | `POST /api/v1/jobs` → 轮询 `/api/v1/jobs/{id}` | 长场景（soak/ladder）、WebUI 面板、需中途查状态/终止 |

---

## 7. 被测服务接入指南（`plugins/`）

各 SUT 的调优与接入模板在 `plugins/`：

| 插件 | 内容 |
|:---|:---|
| `nginx/` | nginx 反代/Web 压测配置模板与调优（worker、epoll、rlimit） |
| `envoy/` | Envoy 高吞吐压测配置指南与验证钩子 |
| `generic_http/` | 任意 HTTP/1.1/2/3 微服务（Go/Rust/Java/Python/Node/C++）经 REST API 接入 CI |
| `zlstack/` | AF_XDP / DPDK 内核旁路栈深度诊断（RSS 分布、XSK UMEM 水位、UDS 控制面） |

---

## 8. 本仓库自身的 CI（`.github/workflows/ci.yml`）

zlbench 自身的门禁：并行检出 zlcore / zlquic / zlstack-abi，装 ngtcp2 + nginx + 依赖，
构建后跑 `zig build test` 与 `scripts/` 下的 CLI/集成/安全/导出器/发布冒烟门禁。
Zig `0.16.0` + ngtcp2 `1.25.0`。
