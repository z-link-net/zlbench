# 20 · Agent 协议与 RPC 接口

> `zlbench agent` 的 HTTP RPC 协议、任务状态机、多任务槽模型与 T0 屏障；集群编排概览见
> [分布式与集群](06-distributed-cluster.md)。

## 1. Agent 概述

Agent 常驻发压机（`src/agent/agent.zig`），默认监听 `127.0.0.1:9091`。它接收控制机的
HTTP RPC 请求，在本地派生 `zlbench` 子进程执行压测，并按 T0 屏障对齐发射时刻。

启动方式：

```bash
./zig-out/bin/zlbench agent                       # 默认 127.0.0.1:9091
./zig-out/bin/zlbench agent --port 9092           # 自定义端口
./zig-out/bin/zlbench agent --host 0.0.0.0        # 跨机（需 ZLBENCH_API_TOKEN，否则拒启）
./zig-out/bin/zlbench agent --max-tasks 4         # 支持同时 4 个并发任务
```

## 2. RPC 端点

### 2.1 健康探针

```
GET /agent/v1/health
```

响应（200）：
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

成功（200）：
```json
{
  "status": "scheduled",
  "task_id": "task_0",
  "message": "Task scheduled, waiting for T0 barrier"
}
```

忙碌（429）：
```json
{
  "status": "busy",
  "busy_tasks": 1,
  "max_tasks": 1,
  "message": "All task slots occupied"
}
```

> 额度用满直接返回 429，不排队，也不返回受理状态：避免任务被静默丢弃却对外显示"已受理"。

目标拒绝（403）：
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

运行中（200）：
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

完成（200）：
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

响应（200）：
```json
{
  "status": "stopping",
  "task_id": "task_0",
  "message": "Stop signal sent"
}
```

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

状态转换：

- `IDLE → SCHEDULED`：`task/dispatch` 成功；`SCHEDULED → RUNNING`：T0 时刻（`start_at_ns`）到达，子进程启动
- `RUNNING → COMPLETED`：退出码 0；`RUNNING → FAILED`：退出码 ≠ 0，或收到 stop 信号

## 4. 多任务槽

### 4.1 数据结构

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
- 每个槽独立，指标互不覆盖；`task_id` 格式为 `task_<slot_index>`（如 `task_0`, `task_1`）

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

上限 16 的原因：再往上瓶颈在 CPU 与网卡队列，不在槽位；16 已能覆盖一机多 IP 多队列发压。

## 5. T0 发射屏障

### 5.1 时序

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
const barrier_ns: u64 = if (base_cli_cfg.start_at_ns > 0)
    base_cli_cfg.start_at_ns
else
    time.wallNs() + 3_000_000_000;
```

- `T0 = wallNs() + 3s`：用墙上时钟而非单调时钟，因为 `start_at_ns` 由控制机下发，
  `CLOCK_MONOTONIC` 基准跨机器不可比
- 随 dispatch 下发 `start_at_ns`，各 Agent 线程等到 T0 再起子进程

### 5.3 到点方式

- 编排节点下发 `start_at_ns`（墙钟），agent 用 `time.wallNs()` 比较。不用 `CLOCK_MONOTONIC`，
  各机器的单调时钟基准不可比。
- 距 t0 超过 60s 视为配置错误，任务直接失败，不等待。
- 未到点前按 20ms 步长 `sleepNs`，每步检查 `stop_requested`，所以停止请求最多延迟 20ms 生效。

## 6. 停机语义

Agent 收到 SIGTERM 不是立刻退：先给每个在跑任务槽打停止标记，再有界排空（8s 预算，每 100ms 检查一次），等子进程在
tick 点落终态、输出部分报表，并在日志写"已通知 N 个在跑任务收尾（未排空 M 个）"。

M>0 表示子进程未在超时内退出，是真丢数据，不要当成正常退出。

## 7. 安全

Agent 与 UI 共用同一套安全护栏（`src/security/guard.zig`）：

- 默认只监听 `127.0.0.1`；`--host` 绑非回环且未设 `ZLBENCH_API_TOKEN` 时 **拒绝启动（退出码 2）**，仅显式 `ZLBENCH_INSECURE_UNAUTH_BIND=1` 告警放行（RPC 未鉴权）
- 目标白名单：`ZLBENCH_TARGET_ALLOWLIST` 收敛可派发目标
- 元数据地址拦截：`169.254.*` / `fe80::/10` / `metadata*` 一律拒绝
- 命令注入防护：目标 URL 经 `isSafeUrlForShell` 白名单校验

详见 [安全](09-security.md)。

## 8. 与编排侧的集成

SSH 模式（`cluster.zig`）：

```bash
./zig-out/bin/zlbench run -D -c 6000 http://192.168.2.148:8080/
```

`cluster.zig` 经 SSH 向各节点派生 `zlbench` 子进程：免常驻部署，代价是每轮 ssh 启动的时间抖动。

Agent 模式（`cluster_manager.zig`）：

```toml
[cluster]
agent_mode = true
agent_port = 9091
hosts = ["192.168.2.31", "192.168.2.32"]
```

```bash
./zig-out/bin/zlbench run -D -c 6000 http://192.168.2.148:8080/
```

- `cluster_manager.zig` 经 HTTP RPC 向常驻 Agent 派发，按 T0 齐发，省掉 ssh 拉起进程的抖动；
  指标流式聚合：轮询各节点 `task/status` 加权合并

## 相关页面

- 集群编排概览 → [分布式与集群](06-distributed-cluster.md)，安全护栏 → [安全](09-security.md)
- 长驻部署 → [systemd 部署](11-deployment.md)，引擎内部 → [引擎内部机制](19-engine-internals.md)
