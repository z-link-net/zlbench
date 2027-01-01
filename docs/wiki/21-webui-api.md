# 21 · WebUI API 参考

`zlbench ui` 内嵌 HTTP 服务的 REST 接口说明，面向 CI 集成与前端开发。概览见
[Web 控制台与 CI/CD 门禁集成](10-cicd-integration.md)，安全口径见 [安全姿态](09-security.md)。

## 1. 服务启动

```bash
./zig-out/bin/zlbench ui --port 8091                                    # 默认 127.0.0.1
ZLBENCH_API_TOKEN=<token> ./zig-out/bin/zlbench ui --port 8091 --host 0.0.0.0  # 跨机（需令牌）
```

- 默认只监听 `127.0.0.1`；非回环绑定且无令牌时 **拒绝启动（退出码 2）**，显式 `ZLBENCH_INSECURE_UNAUTH_BIND=1` 才告警放行（见 [安全姿态](09-security.md) §1）。
- 静态资源优先从文件系统读取，失败回退嵌入版本。

## 2. 鉴权

| 方式 | Header |
|:---|:---|
| Bearer Token | `Authorization: Bearer <token>` |
| API Token | `X-API-Token: <token>` |

- 令牌由 `ZLBENCH_API_TOKEN` 配置；未配置时 `authorized()` 放行，但非回环启动已被 fail-closed 拦截（§1 旁路除外）。
- 所有 POST 写操作端点、敏感 GET（`/api/*`、`/metrics`、`/ws/realtime`）与 `GET /api/jobs/import` 走 `authorized()` 校验，未通过返回 401；POST 另校验 Host/同源（403）与 JSON Content-Type（415）。比较为常量时间（`security/guard.zig::tokenEquals`），长度不同也走完整比对。

## 3. 端点一览

### 3.1 静态资源与状态查询

| 路径 | 方法 | 作用 |
|:---|:---|:---|
| `/` `/index.html` | GET/HEAD | SPA 首页 |
| `/assets/*` | GET | 静态资源（CSS/JS/图片，支持文件系统热更新） |
| `/api/status` | GET | 当前服务状态 JSON |
| `/api/scenarios` | GET | TOML 里的长稳预设：`soak.duration_s`/`concurrency` 与 `sla.min_qps`/`max_p99_ms`/`max_error_rate` |
| `/api/cluster` | GET | 集群节点列表（前端渲染节点选择用） |
| `/api/cluster/nodes` | GET | 集群节点列表（别名） |

### 3.2 作业管理

| 路径 | 方法 | 作用 |
|:---|:---|:---|
| `/api/v1/jobs` `/api/jobs` | GET | 作业列表（序列化失败显式 500，不静默回 0 字节） |
| `/api/v1/jobs/{id}` | GET | 作业详情 |
| `/api/v1/jobs/{id}/evidence` | GET | 任务判定、请求账目、各端点指标及已保存的运行配置 |
| `/api/v1/jobs/{id}/summary.md` | GET | 作业 Markdown 摘要 |
| `/api/v1/jobs/{id}/report.html` | GET | 作业 HTML 报表 |
| `/api/v1/jobs/{id}/metrics` | GET | 作业 Prometheus 指标 |
| `/api/v1/jobs/{id}/soak` | GET | 已保存的长稳区间明细；没有则 404 |
| `/api/v1/jobs/{id}/pin` | POST | 固定已完成、样本有效且包含已保存证据的任务 |
| `/api/v1/jobs/{id}/unpin` | POST | 解除固定；已轮转出近期历史的任务随之从管理页移除 |

固定基线存在 `ZLBENCH_JOB_STORE` 路径加 `.baselines.json` 的独立文件里，最多 32 条，
解除前不参与近期历史轮转。任务列表返回 `baseline_pinned` 与 `archived_only`，
固定任务仍用原 ID 读取详情、导出或重跑。

### 3.3 导出、实时推送与压测执行

| 路径 | 方法 | 作用 |
|:---|:---|:---|
| `/api/export*` | GET | 指标导出（CSV/JUnit/HTML 等） |
| `/metrics` | GET | Prometheus 抓取端点 |
| `/ws/realtime` | WS | WebSocket 实时推送（压测中的 QPS/P50/P99 等） |
| `/api/v1/benchmark` `/api/benchmark` | POST | 阻塞式同步门禁：SLA PASS=200 / FAIL=412 |
| `/api/v1/jobs` `/api/jobs` `/api/start` | POST | 异步 Job 提交，返回 job_id 与 poll_url |
| `/api/v1/jobs/{id}/rerun` | POST | 用保存的运行配置重跑，分配新 job_id |
| `/api/v1/jobs/import` `/api/jobs/import` | POST | 导入 `zlbench run` 的文本输出，生成一条历史记录 |
| `/api/cluster/preflight` | POST | 分布式预检：逐端点检查连通性与容量 |
| `/api/stop` | POST | 请求停止当前任务 |

POST 端点（含上表的 `/pin`、`/unpin`）为写操作，需鉴权，见 §2。

- 预检请求必须带 `nodes` 且 `distributed=true`，否则 400。预检只读、不建任务；
  有端点 `failed` 时返回 409 与逐端点原因。整体等待预算 5s，最多 8 个后台线程并行。
- 导入接口接受 `{"log": "..."}`，识别 `Requests:` / `Throughput:` 摘要行；成功返回 201
  与 `job_id`/`qps`/`p99_ms`/`sample_valid`/`sla_pass`，空日志、非 JSON、无法识别均返回 400。
- 重跑复用原任务的鉴权、目标检查与分布式预检。保存的配置缺失、版本不符、或集群传输与端点
  顺序变化时返回 409。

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
| `url` | string | 必填 | 目标 URL |
| `concurrency` | int | 100 | 并发连接数 |
| `duration_s` | int/float | 10 | 压测时长（秒） |
| `sla_p99_ms` | float | 50 | P99 延迟上限（SLA 门禁） |
| `protocol` | string | auto | h1/h2/h3/ws/grpc |
| `streams` | int | 1 | 每连接并发流（H2/H3） |
| `thread_count` | int | 自动 | worker 数，分布式时每个端点按所得连接数设上限 |
| `warmup_s` | int/float/null | 自动 | 预热秒数，`0` 显式关闭预热 |
| `cpu_offset` | int | 0 | 在允许的 CPU 列表中的绑核偏移 |
| `rate_limit` | int/null | 不限速 | 单机或每个端点的目标 QPS |
| `global_rate_limit` | int/null | 未设置 | 分布式 H1/H2/H3 吞吐任务的总目标 QPS。按端点均分，余量按顺序分配，至少覆盖端点数，与 `rate_limit` 互斥 |
| `sut_id` | string/null | 未设置 | 操作方填写的被测服务构建 ID，最多 128 字节，用于历史版本对照 |
| `method` | string | GET | HTTP 方法 |
| `headers` | string[] | — | 自定义请求头 |
| `body` | string | — | 请求体 |

这些发压参数同样可用于异步提交，随任务保存并支持历史重跑。`/evidence` 返回
`evidence`、`nodes` 与 `run_config`，HTML 与 Markdown 导出附带同一份证据；旧历史
缺少完整终态快照时，`evidence.report` 为 `null`。

历史页可按同版本复跑、发压端版本或被测服务版本对照。版本对照要求两边都有 `sut_id`，
并检查声明的变化与逐端点发压二进制指纹是否相符；凑满三组同负载、同绑核、同版本的
有效配对后，页面汇总 QPS、p99 与每次完成请求的 CPU 中位数及最小、最大值。

### 4.2 响应

SLA 达标（200）：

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

SLA 违规（412）：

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

- 压测在专用线程内跑完才返回（`Thread.spawn`，不占 accept 线程）。
- 超时由 `duration_s` 决定，另有约 1s 汇总开销；调用方 HTTP 超时建议 `duration_s + 10s`。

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

响应（201）：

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

响应（200）：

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

`queued` 已登记等待执行；`running` 正在执行；`completed` 正常完成；
`failed` 异常终止或 SLA 违规；`cancelled` 被 `/api/stop` 取消。

### 5.4 并发上限

- 同一时刻只跑一个压测作业；已有作业在跑时提交，`POST /api/v1/jobs` 与
  `POST /api/v1/benchmark` 返回 429（`Another benchmark is already running`）。
- `ZLBENCH_MAX_CONCURRENT`（默认 64）限制并发客户端连接数，超过直接回 429。

## 6. 任务落盘与恢复

- `ZLBENCH_JOB_STORE` 指定落盘路径，格式为 JSONL append-only 事件流。
- UI 重启或崩溃自愈后从落盘回放恢复历史；非终态（QUEUED/RUNNING）落成 FAILED，
  因为进程已退出，任务实际没跑完。
- 写盘失败只 WARN，不中断压测。

## 7. WebSocket 实时推送

连接 `ws://127.0.0.1:8091/ws/realtime` 后，服务端定期推送 JSON：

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

## 相关页面

- CI/CD 门禁集成 → [Web 控制台与 CI/CD 门禁集成](10-cicd-integration.md)
- 安全口径 → [安全姿态](09-security.md)
- 作业模型（落盘/恢复） → [Web 控制台与 CI/CD 门禁集成](10-cicd-integration.md) §2
- Agent RPC → [Agent 协议与 RPC 接口](20-agent-protocol.md)
