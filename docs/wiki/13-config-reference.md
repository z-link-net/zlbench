# 13 · 配置参考（zlbench.toml）

本文逐字段列出 `zlbench.toml` 的配置项、类型、默认值与校验规则，来源为
`src/config/config.zig`（`ZlbenchConfig.parseContent`）。所有字段**可选**——缺省即用默认值；
`zlbench init` 生成的模板不含全部字段，但解析器识别下面列出的所有键。

> 加载顺序：`-C <file>` 指定文件；否则若当前目录存在 `zlbench.toml` 则加载；都没有则用纯默认值
> （`loadDefaultOrFile`）。文件读取上限 1 MiB。CLI 参数与 TOML 的关系见 §9。

---

## 1. `[target]` —— 被测目标

| 字段 | 类型 | 默认 | 说明 / 校验 |
|:---|:---|:---|:---|
| `url` | string | `http://127.0.0.1:8080/` | 完整访问 URL |
| `ip` | string? | `null` | 目标主机 IP（可空，从 url 解析） |
| `port` | int | `8080` | 基础端口。`<1` 或 `>65535` → **`error.InvalidPort`** |
| `protocol` | string | `"auto"` | `h1` / `h2` / `h3` / `auto`（大小写不敏感，见 CLI §3） |
| `iface` | string | `""`（未设置） | 压测机侧网卡名（多 IP 打流/绑定源地址用，可省略；不会回落到写死的环境网卡名） |
| `ports` | int[] | `[8080]` | 多端口分流的目标端口列表。每个端口都校验 `1..65535`，否则 `InvalidPort` |

---

## 2. `[cluster]` —— 集群与发压拓扑

| 字段 | 类型 | 默认 | 说明 / 校验 |
|:---|:---|:---|:---|
| `bind_ip` | string? | `null` | 控制机发流源网卡 IP（无 generators/hosts 时的兜底 endpoint） |
| `hosts` | string[] | `[]` | 集群发压节点列表（每台一个 endpoint） |
| `ssh_user` | string | `"root"` | SSH 登录用户 |
| `remote_bin` | string | `"/usr/local/bin/zlbench"` | 远端二进制路径（与 systemd 单元写死路径一致，见 [部署](11-deployment.md) §7） |
| `agent_mode` | bool | `false` | **true=Agent RPC 派发**（`task/dispatch`），false=SSH 即时派生（见 [分布式](06-distributed-cluster.md)） |
| `agent_port` | int | `9091` | Agent RPC 端口。`<1`/`>65535` → `InvalidPort` |
| `sha_check` | bool | `true` | 分发前远端构建 sha 一致性门（fail-closed）；仅开发机自证场景可关 |
| `host_key_policy` | string | `"no"` | ssh `StrictHostKeyChecking`：`no` \| `accept-new` \| `yes` \| `strict`；未知值回落 `no` |

### `[[cluster.generators]]` —— 发压机 + 多 VIP（6-IP 打流）

每段是一个表数组元素：

| 字段 | 类型 | 说明 |
|:---|:---|:---|
| `ip` | string | 该发压机的 ssh_host（管理地址） |
| `vips` | string[] | 该机上的额外源 VIP，用于多 IP 打流 |

**Endpoint 展开规则**（`getEndpoints`）：

```
若 generators 非空：
  每个 gen → (ssh_host=gen.ip, bind_ip=gen.ip)          # 主机自身一行
             + 对每个 vip → (ssh_host=gen.ip, bind_ip=vip) # 每个 VIP 一行
否则若 hosts 非空：
  每个 h → (ssh_host=h, bind_ip=h)
否则：
  (ssh_host=127.0.0.1, bind_ip=bind_ip orelse "")
```

示例（模板里的 2 台 × 各 1 IP + 2 VIP）展开为 **6 个 endpoint**：
`31(host), 34, 35, 32(host), 36, 37`。节点去重（如状态列表）按 `ssh_host`。

`--nodes ip1,ip2` → `getEndpointsFiltered` 只保留 `ssh_host` 命中的 endpoint。

---

## 3. `[ladder]` —— 阶梯扫描

| 字段 | 类型 | 默认 | 说明 / 校验 |
|:---|:---|:---|:---|
| `gradients` | int[] | `[5000,10000,20000,30000,50000]` | 并发梯度。任一 `<=0` → **`error.InvalidGradient`** |
| `duration_s` | float | `15.0` | 每档时长（秒） |
| `cooldown_s` | float | `5.0` | 档间冷却 |
| `threads` | int | `4` | 每发压实例线程数。`<=0` → **`error.InvalidThreadCount`** |
| `streams` | int | `1` | 每连接并发流（H2/H3）。`<=0` → **`error.InvalidStreamCount`** |
| `repeat` | int | `3` | 每档重复次数；`>1` 报告 min/max/stddev/95%CI。解析时 `@max(1,·)` 兜底 |
| `stop_on_fail` | bool | `true` | SLA 失败停更高档（fail-fast）；`--keep-going` 覆盖 |

---

## 4. `[soak]` —— 长稳浸泡

| 字段 | 类型 | 默认 | 说明 / 校验 |
|:---|:---|:---|:---|
| `duration_s` | float | `3600.0` | 总时长（默认 1 小时） |
| `interval_s` | float | `60.0` | 采样周期 |
| `concurrency` | int | `10000` | 长稳并发。`<=0` → **`error.InvalidConcurrency`** |
| `cooldown_s` | float | `10.0` | 阶段冷却 |
| `max_rss_growth_pct` | float | `0.0` | 相对首窗口的最大 RSS 漂移 %；**0=只报告不门禁**，`>0` 超限判 FAIL（抓长稳内存泄漏） |

---

## 5. `[sla]` —— 服务质量门禁

| 字段 | 类型 | 默认 | 说明 |
|:---|:---|:---|:---|
| `min_qps` | float | `100.0` | 通过所需最低 QPS |
| `max_p99_ms` | float | `1000.0` | 通过允许的最高 P99（毫秒） |
| `max_error_rate` | float | `1.0` | 允许最高错误率 %（1.0 即 1%） |

---

## 6. `[baseline]` —— 基线回归对比

| 字段 | 类型 | 默认 | 说明 |
|:---|:---|:---|:---|
| `file` | string | `baseline.json` | 历史基线文件路径 |
| `qps_regression_pct` | float | `5.0` | 允许最大 QPS 衰退 % |
| `p99_regression_pct` | float | `20.0` | 允许最大 P99 恶化 % |
| `max_error_rate_pct` | float | `1.0` | 允许最大错误率 |

---

## 7. `[adaptive]` —— 闭环拐点探测

> 这些键解析器**支持**，但 `zlbench init` 模板未包含；既可写进 TOML，也可用同名 CLI 选项。

| 字段 | 类型 | 默认 | CLI 等价 | 说明 |
|:---|:---|:---|:---|:---|
| `init_concurrency` | int | `100` | `--init-concurrency` | 起始并发 |
| `max_concurrency` | int | `20000` | `--max-concurrency` / `--max-conns` | 搜索并发上限 |
| `step_duration_s` | float | `2.0` | `--step-duration` | 每步探测时长 |
| `cooldown_s` | float | `1.0` | `--cooldown` | 步间冷却 |
| `backoff_ratio` | float | `0.75` | `--backoff` | 退化乘性回退比 |
| `max_p99_ms` | float | `50.0` | `--sla-p99` | P99 熔断边界 |
| `circuit_breaker_error_rate` | float | `2.0` | — | 错误率熔断阈值 % |
| `max_steps` | int | `15` | `--max-steps` | 搜索步数上限（防异常目标无限阶梯）；解析时 `@max(1,·)` |

---

## 8. 校验错误一览

配置解析失败会返回命名错误（对应 CLI 退出码，见 [CLI 参考](03-cli-reference.md) §7）：

| 错误 | 触发 |
|:---|:---|
| `error.InvalidPort` | `port` / `ports[]` / `agent_port` 越界 `1..65535` |
| `error.InvalidGradient` | `ladder.gradients` 含 `<=0` |
| `error.InvalidThreadCount` | `ladder.threads <= 0` |
| `error.InvalidStreamCount` | `ladder.streams <= 0` |
| `error.InvalidConcurrency` | `soak.concurrency <= 0` |
| TOML 语法错误 | `toml.parse` 失败（文件非法） |

---

## 9. CLI 参数 vs TOML 的优先级

- `-C <file>` 或存在 `zlbench.toml` 时加载结构化配置（target/cluster/ladder/soak/sla/baseline/adaptive）。
- 命令行显式选项（`-c`/`-d`/`-g`/`--repeat` 等）在 `Config.parseArgs` 内消费，用于**运行期覆盖**对应维度。
- 场景子命令只消费与其相关的配置子集（如 `ladder` 用 `[ladder]`+`[sla]`，`adaptive` 用 `[adaptive]`+`[sla]`）。
- `[cluster]` 仅在 `-D` / 分布式路径生效；`agent_mode` 决定 SSH 还是 Agent RPC 派发。

---

## 10. 完整最小可用示例

```toml
[target]
url = "http://127.0.0.1:8080/"
protocol = "h2"

[sla]
min_qps = 5000
max_p99_ms = 50
max_error_rate = 0.1

[ladder]
gradients = [1000, 5000, 10000]
repeat = 3
stop_on_fail = true
```

```bash
./zig-out/bin/zlbench ladder -C zlbench.toml            # 用配置跑阶梯 + SLA 门禁
```

---

## 相关页面

- CLI 覆盖参数 → [CLI 参考](03-cli-reference.md)
- 阶梯统计口径 → [度量与测量严谨性](07-metrics-measurement.md)
- 集群/Agent 派发 → [分布式与集群](06-distributed-cluster.md)
- 配置加载失败排查 → [排障与 FAQ](14-troubleshooting-faq.md)
