# 21 · WebUI API 参考

> 本文是 `zlbench ui` 内嵌 HTTP 服务的完整 REST API 参考，面向 CI/CD 集成与前端开发者。
> 概览见 [Web 控制台与 CI/CD 门禁集成](10-cicd-integration.md)，安全口径见 [安全姿态](09-security.md)。

---

## 1. 服务启动

```bash
./zig-out/bin/zlbench ui --port 8091                                    # 默认 127.0.0.1
ZLBENCH_API_TOKEN=<token> ./zig-out/bin/zlbench ui --port 8091 --host 0.0.0.0  # 跨机（需令牌）
```

- 默认只监听回环 `127.0.0.1`；非回环绑定无令牌时**拒绝启动**（退出码 2）。
- 静态资源优先从文件系统热更新读取，失败回退到嵌入版本。

---

## 2. 鉴权

| 方式 | Header |
|:---|:---|
| Bearer Token | `Authorization: Bearer <token>` |
| API Token | `X-API-Token: <token>` |

- 令牌由 `ZLBENCH_API_TOKEN` 环境变量配置
- 比较为**常量时间**（`security::tokenEquals`），防逐字节时序侧信道
- 未配置令牌时仅回环可达
- 所有 POST 写操作端点统一 `authorized()` 校验，未过返回 **401**

---

## 3. 端点一览

### 3.1 静态资源

| 路径 | 方法 | 作用 |
|:---|:---|:---|
| `/` `/index.html` | GET/HEAD | SPA 首页（暗黑玻璃拟态） |
| `/assets/*` | GET | 静态资源（CSS/JS/图片，支持文件系统热更新） |

### 3.2 状态查询

| 路径 | 方法 | 作用 |
|:---|:---|:---|
| `/api/status` | GET | 当前服务状态 JSON |
| `/api/cluster` | GET | 集群节点列表（前端渲染节点选择用） |
| `/api/cluster/nodes` | GET | 集群节点列表（别名） |

### 3.3 作业管理

| 路径 | 方法 | 作用 |
|:---|:---|:---|
| `/api/v1/jobs` `/api/jobs` | GET | 作业列表（序列化失败显式 500，不静默回 0 字节） |
| `/api/v1/jobs/{id}` | GET | 作业详情 |
| `/api/v1/jobs/{id}/summary_md` | GET | 作业 Markdown 摘要 |
| `/api/v1/jobs/{id}/report_html` | GET | 作业 HTML 报表 |
| `/api/v1/jobs/{id}/metrics` | GET | 作业 Prometheus 指标 |

### 3.4 指标导出

| 路径 | 方法 | 作用 |
|:---|:---|:---|
| `/api/export*` | GET | 指标导出（CSV/JUnit/HTML 等） |
| `/metrics` | GET | Prometheus 抓取端点 |

### 3.5 实时推送

| 路径 | 方法 | 作用 |
|:---|:---|:---|
| `/ws/realtime` | WS | WebSocket 实时推送（压测进行中的 QPS/P50/P99 等） |

### 3.6 压测执行（写操作，需鉴权）

| 路径 | 方法 | 作用 |
|:---|:---|:---|
| `/api/v1/benchmark` `/api/benchmark` | **POST** | **阻塞式同步门禁**：SLA PASS=200 / FAIL=412 |
| `/api/v1/jobs` `/api/jobs` `/api/start` | **POST** | **异步 Job 提交**：返回 job_id 与 poll_url |
| `/api/stop` | **POST** | 请求停止当前任务 |

---

## 4. 阻塞式同步门禁 API

### 4.1 请求

```
POST /api/v1/benchmark
Content-Type: application/json
Authorization: Bearer <token>

{
  "project": "payment-service",
  "url": "http://192.168.2.148:8080/",
  "concurrency": 2000,
  "duration_s": 10,
  "sla_p99_ms": 20,
  "protocol": "h2",
  "streams": 10
}
```

| 字段 | 类型 | 默认 | 说明 |
|:---|:---|:---|:---|
| `project` | string | — | 项目名（写进报告元数据） |
| `url` | string | **必填** | 目标 URL |
| `concurrency` | int | 100 | 并发连接数 |
| `duration_s` | int/float | 10 | 压测时长（秒） |
| `sla_p99_ms` | float | 50 | P99 延迟上限（SLA 门禁） |
| `protocol` | string | auto | h1/h2/h3/ws/grpc |
| `streams` | int | 1 | 每连接并发流（H2/H3） |
| `method` | string | GET | HTTP 方法 |
| `headers` | string[] | — | 自定义请求头 |
| `body` | string | — | 请求体 |

### 4.2 响应

**SLA 达标**（200）：
```json
{
  "status": "pass",
  "qps": 25890.3,
  "p50_ms": 0.78,
  "p99_ms": 1.98,
  "requests_completed": 258903,
  "requests_failed": 0,
  "status_2xx": 258903,
  "duration_s": 10.0,
  "concurrency": 2000,
  "valid": true
}
```

**SLA 违规**（412）：
```json
{
  "status": "fail",
  "qps": 18234.5,
  "p50_ms": 1.52,
  "p99_ms": 28.7,
  "requests_completed": 182345,
  "requests_failed": 12,
  "status_2xx": 182333,
  "status_5xx": 12,
  "duration_s": 10.0,
  "concurrency": 2000,
  "valid": false,
  "validity_reason": "sla_p99_exceeded"
}
```

### 4.3 阻塞语义

- 压测在专用线程内跑完才返回（`Thread.spawn`，不阻塞 accept 线程）
- 超时由 `duration_s` 决定，外加约 1s 汇总开销
- CI 调用方应设置合理的 HTTP 超时（建议 `duration_s + 10s`）

---

## 5. 异步作业 API

### 5.1 提交作业

```
POST /api/v1/jobs
Content-Type: application/json
Authorization: Bearer <token>

{
  "project": "payment-service",
  "url": "http://192.168.2.148:8080/",
  "concurrency": 5000,
  "duration_s": 300,
  "scenario": "run",
  "sla_p99_ms": 50
}
```

**响应**（202）：
```json
{
  "job_id": "job_20261030_120000_abc123",
  "status": "queued",
  "poll_url": "/api/v1/jobs/job_20261030_120000_abc123"
}
```

### 5.2 轮询作业状态

```
GET /api/v1/jobs/job_20261030_120000_abc123
```

**响应**（200）：
```json
{
  "job_id": "job_20261030_120000_abc123",
  "status": "running",
  "progress_pct": 35.2,
  "elapsed_s": 105.6,
  "qps": 24830,
  "p50_ms": 0.85,
  "p99_ms": 2.34,
  "requests_completed": 2622348
}
```

### 5.3 作业状态

| 状态 | 语义 |
|:---|:---|
| `queued` | 已排队，等待执行 |
| `running` | 正在执行 |
| `completed` | 正常完成 |
| `failed` | 异常终止 / SLA 违规 |
| `cancelled` | 被 `/api/stop` 取消 |

### 5.4 并发上限

`ZLBENCH_MAX_CONCURRENT`（默认 64）限制同时运行的作业数。超限时 `POST /api/v1/jobs`
返回 **503**。

---

## 6. 任务落盘与恢复

- `ZLBENCH_JOB_STORE` 指定落盘路径（JSONL append-only 事件流）
- UI 重启/崩溃自愈后从落盘回放恢复历史
- 非终态（QUEUED/RUNNING）恢复时落成为 **FAILED**（进程已退，事实上没跑完）
- 写失败只 WARN，**绝不中断压测**

---

## 7. WebSocket 实时推送

```
ws://127.0.0.1:8091/ws/realtime
```

连接后服务端定期推送 JSON 消息：

```json
{
  "type": "progress",
  "qps": 25043,
  "p50_ms": 0.82,
  "p99_ms": 2.15,
  "requests_completed": 250430,
  "requests_failed": 0,
  "rss_kb": 45056,
  "fds": 1024,
  "cpu_pct": 45.3,
  "elapsed_s": 5.2
}
```

完成时推送最终结果：

```json
{
  "type": "complete",
  "status": "pass",
  "qps": 25890,
  "p50_ms": 0.78,
  "p99_ms": 1.98,
  "valid": true
}
```

---

## 8. cURL 速查

```bash
# 健康检查
curl http://127.0.0.1:8091/api/status

# 同步门禁
curl -X POST http://127.0.0.1:8091/api/v1/benchmark \
  -H "Content-Type: application/json" \
  -d '{"url":"http://127.0.0.1:8080/","concurrency":1000,"duration_s":10,"sla_p99_ms":20}'

# 异步作业
curl -X POST http://127.0.0.1:8091/api/v1/jobs \
  -H "Content-Type: application/json" \
  -d '{"url":"http://127.0.0.1:8080/","concurrency":5000,"duration_s":60}'

# 轮询作业
curl http://127.0.0.1:8091/api/v1/jobs/job_20261030_120000_abc123

# 停止
curl -X POST http://127.0.0.1:8091/api/stop

# Prometheus 抓取
curl http://127.0.0.1:8091/metrics

# 带鉴权（跨机）
curl -H "Authorization: Bearer <token>" \
  -X POST http://192.168.2.149:8091/api/v1/benchmark \
  -H "Content-Type: application/json" \
  -d '{"url":"http://192.168.2.148:8080/","concurrency":2000,"duration_s":10,"sla_p99_ms":20}'
```

---

## 相关页面

- CI/CD 门禁集成 → [Web 控制台与 CI/CD 门禁集成](10-cicd-integration.md)
- 安全口径 → [安全姿态](09-security.md)
- 作业模型（落盘/恢复） → [Web 控制台与 CI/CD 门禁集成](10-cicd-integration.md) §2
- Agent RPC → [Agent 协议与 RPC 接口](20-agent-protocol.md)
