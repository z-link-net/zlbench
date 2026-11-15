# 20 · Agent 协议与 RPC 接口

> 本文详细描述 `zlbench agent` 的 HTTP RPC 协议、任务状态机、多任务槽并发模型，
> 以及 T0 纳秒屏障的实现机制。集群编排概览见 [分布式与集群](06-distributed-cluster.md)。

---

## 1. Agent 概述

Agent 是常驻发压机的轻量 Daemon（`src/agent/agent.zig`），默认监听 `127.0.0.1:9091`。
它接收控制机的 HTTP RPC 请求，在本地派生 `zlbench` 子进程执行压测任务，
并通过 T0 纳秒屏障实现多节点同步发射。

### 启动

```bash
./zig-out/bin/zlbench agent                       # 默认 127.0.0.1:9091
./zig-out/bin/zlbench agent --port 9092           # 自定义端口
./zig-out/bin/zlbench agent --host 0.0.0.0        # 跨机（需 ZLBENCH_API_TOKEN，否则拒启）
./zig-out/bin/zlbench agent --max-tasks 4         # 支持同时 4 个并发任务
```

---

## 2. RPC 端点

### 2.1 健康探针

```
GET /agent/v1/health
```

**响应**（200）：
```json
{
  "status": "healthy",
  "role": "agent",
  "cpu_cores": 8,
  "port": 9091,
  "version": "0.5.0",
  "git_sha": "a1b2c3d4e5f6",
  "max_tasks": 1,
  "busy_tasks": 0
}
```

### 2.2 任务派发

```
POST /agent/v1/task/dispatch
Content-Type: application/json
Authorization: Bearer <token>    # 跨机时必须

{
  "target_url": "http://192.168.2.148:8080/",
  "concurrency": 1000,
  "duration_s": 10,
  "protocol": "h2",
  "bind_ip": "192.168.2.31",
  "start_at_ns": 1698662400000000000,
  "json_output": true,
  "sla_p99_ms": 50
}
```

**成功**（200）：
```json
{
  "status": "scheduled",
  "task_id": "task_0",
  "message": "Task scheduled, waiting for T0 barrier"
}
```

**忙碌**（429）：
```json
{
  "status": "busy",
  "busy_tasks": 1,
  "max_tasks": 1,
  "message": "All task slots occupied"
}
```

> **不排队、不假装接受**：额度用满直接返回 429，避免任务被静默丢弃却对外显示"已受理"。

**目标拒绝**（403）：
```json
{
  "status": "rejected",
  "reason": "target rejected: host not in ZLBENCH_TARGET_ALLOWLIST"
}
```

### 2.3 任务状态查询

```
GET /agent/v1/task/status              # 查询最近一次分配的槽
GET /agent/v1/task/status?task=task_0 # 按 task_id 精确查询
```

**运行中**（200）：
```json
{
  "task_id": "task_0",
  "status": "running",
  "elapsed_s": 3.5,
  "qps": 25430,
  "requests_completed": 89005,
  "requests_failed": 0,
  "status_2xx": 89005,
  "p50_ms": 0.82,
  "p99_ms": 2.15,
  "errors_connect": 0,
  "errors_timeout": 0
}
```

**完成**（200）：
```json
{
  "task_id": "task_0",
  "status": "completed",
  "valid": true,
  "qps": 25890,
  "p50_ms": 0.78,
  "p99_ms": 1.98,
  "requests_completed": 258900,
  "requests_failed": 0,
  "duration_s": 10.0
}
```

### 2.4 任务停止

```
POST /agent/v1/task/stop?task=task_0
# 或
GET /agent/v1/task/stop?task=task_0
```

**响应**（200）：
```json
{
  "status": "stopping",
  "task_id": "task_0",
  "message": "Stop signal sent"
}
```

---

## 3. 任务状态机

```
IDLE → SCHEDULED →（T0 到点）→ RUNNING → COMPLETED
                                       └→ FAILED
```

| 状态 | 语义 |
|:---|:---|
| `IDLE` | 任务槽空闲，可接受新任务 |
| `SCHEDULED` | 已接收任务，等待 T0 屏障时刻 |
| `RUNNING` | 压测正在执行中 |
| `COMPLETED` | 压测正常完成，指标可用 |
| `FAILED` | 压测异常终止（子进程崩溃/超时/SLA 违规） |

### 状态转换触发

- `IDLE → SCHEDULED`：`task/dispatch` 成功
- `SCHEDULED → RUNNING`：T0 屏障时刻到达（`start_at_ns`），子进程启动
- `RUNNING → COMPLETED`：子进程退出码 0
- `RUNNING → FAILED`：子进程退出码 ≠ 0，或收到 stop 信号

---

## 4. 多任务槽

### 4.1 设计

```zig
TaskSlot = struct {
    status: AgentTaskStatus = .idle,
    task_id: []const u8 = "",
    child_pid: ?i32 = null,
    start_ns: u64 = 0,
    t0_barrier_ns: u64 = 0,
    // ... 实时指标缓存
};

AgentDaemon = struct {
    slots: [MAX_TASKS]TaskSlot,
    max_tasks: usize,
    // ...
};
```

- `--max-tasks <N>`（或 `ZLBENCH_AGENT_MAX_TASKS`）：默认 1，上限 16
- 每个槽独立，互不覆盖指标
- `task_id` 格式：`task_<slot_index>`（如 `task_0`, `task_1`）

### 4.2 向后兼容

- 不带 `task` 参数的 `status`/`stop` 仍读写"最近一次分配的槽"
- `max_tasks=1` 时与单槽实现完全等价，旧编排侧契约不变

### 4.3 并发限制

```bash
# Agent A：1 个任务（默认）
./zig-out/bin/zlbench agent

# Agent B：4 个并发任务
./zig-out/bin/zlbench agent --max-tasks 4

# 环境变量方式
export ZLBENCH_AGENT_MAX_TASKS=4
./zig-out/bin/zlbench agent
```

上限 16 的理由：再往上瓶颈已在 CPU/网卡队列而非槽位；16 足够覆盖一机多 IP 多队列发压。

---

## 5. T0 纳秒发射屏障

### 5.1 原理

```
控制机                    Agent-0    Agent-1    ... Agent-N
   │                         │          │            │
   ├─ dispatch(T0=now+2s) ──→│          │            │
   │                         ├ SCHEDULED ├ SCHEDULED ├ SCHEDULED
   │                         │          │            │
   │                    ... 1.5s ...    │            │
   │                         │          │            │
   │              T0 ──────→├ RUNNING   ├ RUNNING    ├ RUNNING
   │                         │ (齐发)    │ (齐发)     │ (齐发)
```

### 5.2 计算

```zig
fn computeT0Barrier(delay_ms: u64) u64 {
    return time.wallNs() + delay_ms * 1_000_000;
}
```

- `T0 = wallNs() + delay_ms`（墙上时钟，非单调时钟）
- 随 dispatch 请求下发 `start_at_ns`
- 各 Agent 线程忙等到 T0 齐发

### 5.3 忙等待精度

```zig
while (time.wallNs() < t0_barrier) {
    // 短忙等（最后 1ms 内 spin），之前用 sleepNs 粗等
}
```

- 远期（>1ms）：`sleepNs(100us)` 粗等
- 近期（<1ms）：spin 精等
- 目标精度：亚毫秒级同步

---

## 6. 停机语义

Agent 收到 SIGTERM 不是立刻退，而是：

1. 给每个在跑任务槽打停止标记
2. 有界排空（≤5s）：等子进程在 tick 点落终态
3. 输出部分报表
4. 日志写"已通知 N 个在跑任务收尾（未排空 M 个）"

**M>0 = 真丢数据**（子进程未在超时内退出），不要当成正常退出。

---

## 7. 安全

Agent 与 UI 共用同一套安全护栏（`src/security/guard.zig`）：

- **默认回环**：只监听 `127.0.0.1`
- **非回环需令牌**：`ZLBENCH_API_TOKEN` 未设 + `--host` 非回环 → 拒启（退出码 2）
- **目标白名单**：`ZLBENCH_TARGET_ALLOWLIST` 收敛可派发目标
- **元数据拦截**：`169.254.*` / `fe80::/10` / `metadata*` 永远拒绝
- **命令注入防护**：目标 URL 经 `isSafeUrlForShell` 白名单校验

详见 [安全姿态](09-security.md)。

---

## 8. 与编排侧的集成

### 8.1 cluster.zig（SSH 模式）

```bash
./zig-out/bin/zlbench run -D -c 6000 http://192.168.2.148:8080/
```

- `cluster.zig` 通过 SSH 向各节点派生 `zlbench` 子进程
- 有 SSH 启动抖动，但免常驻部署

### 8.2 agent_cluster.zig（Agent 模式）

```toml
[cluster]
agent_mode = true
agent_port = 9091
hosts = ["192.168.2.31", "192.168.2.32"]
```

```bash
./zig-out/bin/zlbench run -D -c 6000 http://192.168.2.148:8080/
```

- `agent_cluster.zig` 通过 HTTP RPC 向常驻 Agent 派发
- 消除 SSH 启动抖动，支持 T0 纳秒级齐发
- 指标流式聚合：轮询各节点 `task/status`，加权合并

---

## 相关页面

- 集群编排概览 → [分布式与集群](06-distributed-cluster.md)
- 安全护栏 → [安全姿态](09-security.md)
- 长驻部署 → [长驻部署](11-deployment.md)
- 引擎内部机制 → [引擎内部机制深度解析](19-engine-internals.md)
