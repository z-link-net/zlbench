# 06 · 分布式与集群

zlbench 可跨多台发压机做分布式压测，有两条编排路径（SSH 即时下发、Agent 常驻），
指标按一套统一口径聚合。

## 1. 两种发压模式

| 模式 | 触发 | 传输 | 特点 |
|:---|:---|:---|:---|
| SSH 即时下发 | `run -D` / `ladder -D` 等 | `ssh`/`scp` 派生子进程 | 免常驻部署；每轮都要拉 ssh 进程，启动时间不稳 |
| Agent 常驻 + T0 屏障 | 发压机常驻 `zlbench agent`，控制机 `cluster.zig` 经 HTTP RPC 派发 | `POST /agent/v1/task/dispatch` | 省掉每轮 ssh 拉起进程的启动抖动，按 `start_at_ns` 齐发 |

`-D, --distributed` 让场景经 `orchestrator/cluster.zig` 而非本地 `runner.zig` 执行。

## 2. 集群拓扑配置（`zlbench.toml`）

```toml
[cluster]
bind_ip = "192.168.2.149"              # 控制机发流源 IP
hosts   = ["192.168.2.31", "192.168.2.32"]   # 发压节点

[[cluster.generators]]                # 每节点的多 VIP 源地址（6-IP 打流）
ip   = "192.168.2.31"
vips = ["192.168.2.34", "192.168.2.35"]

[[cluster.generators]]
ip   = "192.168.2.32"
vips = ["192.168.2.36", "192.168.2.37"]
```

- Endpoint = `(ssh_host, bind_ip)` 组合；一台主机的多个 VIP 展开为多个发流 endpoint，
  节点去重按 `ssh_host`（逗号分隔列表中的同一主机只记一次）。
- `--nodes ip1,ip2,...` 按 ssh_host 过滤参与节点。

## 3. `cluster` 子命令

```bash
zlbench cluster status     # 或 ping：探测全节点健康/角色/版本
zlbench cluster deploy     # 或 sync：把本地二进制 scp 下发到各节点
zlbench cluster info       # 拓扑与 endpoint 明细
```

`deploy` 的处理：

- 先算本地 `sha256`；scp 后回读远端 sha256 逐一比对，不匹配即 `deploy rejected`。
  本地算不出 sha 或远端读不回，标 `unverified` 或直接拒绝，不假设一致。
- 远端文件写不进去（多因正在被执行）会给出提示：先停远端 agent/ui 再重新 deploy。
- 用 `version --json` 做分发前的构建一致性探测（`RemoteBuildMismatch` → 退出码 1）。

## 4. 远端执行原语 `orchestrator/remote_exec.zig`

远端命令拼装的唯一实现（评审 P2-13）。此前 cluster 与 capacity 各有一套"拼命令→ssh→
失败处理"：capacity 那套未转义造成命令注入，两套失败处理又各自丢 stderr，出错无从查起。
统一后：

- 引号只有一个来源：`isSafeUrlForShell` 对落到远端 shell 命令行的 URL 做白名单校验
  （仅允许字母、数字与有限安全字符，长度 ≤2048），含 shell 元字符一律 fail-closed 拒绝，
  阻断命令注入。
- 失败诊断：回传远端 `stderr` 与 `exit` 码；外层包 `timeout`，防 sshd 挂死或远端卡住。

## 5. Agent Daemon（`agent/agent.zig`）

常驻发压机的 Daemon，默认监听 `127.0.0.1:9091`。

### RPC 端点

| 端点 | 方法 | 作用 |
|:---|:---|:---|
| `/agent/v1/health` | GET | 健康探针（status/role/cpu_cores/port） |
| `/agent/v1/task/dispatch` | POST | 派发压测任务（JSON body 需含 `target_url`） |
| `/agent/v1/task/status` | GET | 查询任务状态与实时指标（`?task=<id>` 精确定位） |
| `/agent/v1/task/stop` | POST/GET | 停止任务（`?task=<id>`） |

### 多任务槽

- `--max-tasks <N>`（或 `ZLBENCH_AGENT_MAX_TASKS`，默认 1，上限 16）：单进程承载 N 个
  并发任务，每任务占一个独立 `TaskSlot`，指标互不覆盖。再往上瓶颈在 CPU 与网卡队列。
- 额度用满时 `task/dispatch` 返回 **429**（带 `busy_tasks`/`max_tasks`），不排队，直接拒绝。
- 派发响应带 `task_id`，`task/status?task=<id>`、`task/stop?task=<id>` 可精确寻址；不带 id 的
  status 仍读"最近一次分配的槽"，`max_tasks=1` 时与单槽实现等价，旧编排侧契约不变。

### 任务状态机

`AgentTaskStatus`：`IDLE → SCHEDULED →（T0 到点）RUNNING → COMPLETED / FAILED`。

### T0 发射屏障

`cluster.zig` 用墙钟算一个统一的将来发射时刻：`T0 = time.wallNs() + 3s`（`--start-at-ns` 非 0
时直接取该值），随 dispatch 下发 `start_at_ns`。3s 余量用于覆盖 ssh 拉起抖动，前提是节点间
做过 NTP 同步。各 Agent 线程等到 T0 再起子进程，省掉逐台 ssh 拉起进程带来的启动偏移。

### 停机语义

收到 SIGTERM 不是立刻退：给每个在跑任务槽打停止哨兵，有界排空（8s 预算，每 100ms 检查一次），线程在 tick 点
落终态、输出部分报表。日志写"已通知 N 个在跑任务收尾（未排空 M 个）"，M>0 才是真丢数据。

## 6. 指标聚合口径

`cluster.zig` 收集各节点 `task/status` 后做加权合并：

- QPS：各节点窗口内 QPS 相加。
- 分位数：合并各节点的直方图原始分布桶（远端上报 histogram 桶，否则只能落 `max_ns`
  兜底）做加权估计。这是近似值，不是全局精确重算（源码注释明示，见
  [已知限制](12-known-limitations.md)）。
- 有效性：各节点自报的 `valid` 与本地守恒检查取 AND——任一节点客户端饱和，整体样本即判无效。
- `--json` 分布式输出含 `nodes` 数组（每 endpoint 一行 host/bind_ip/conns/success/qps/
  p99_ms/requests/status/errors/error_msg），各节点计数之和与聚合值守恒，便于 CI 定位
  劣化节点。单机 `run --json` 不含该字段。

> 口径边界：分布式各节点只做本地区间采样，`--timeseries` 与客户端饱和检测在分布式下
> 自动跳过并告警，不输出曲线或判定。

## 7. `doctor -D` 群体检

对全节点并行执行环境诊断：NUMA、大页、NIC 队列/RSS、fd 上限、somaxconn、tcp 参数等。
发压前先确认发压机自身不是瓶颈。
