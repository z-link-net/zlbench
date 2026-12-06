# 14 · 排障与 FAQ

按"**症状 → 根因 → 修复**"组织，覆盖构建、运行、配置、分布式、控制面、门禁判定、WebUI。
错误串/退出码来源为源码实际定义（`error.*`、HTTP 状态、`printHelp` 提示）。

---

## 0. 退出码速查

| 码 | 含义 | 典型场景 |
|:---|:---|:---|
| `0` | 成功且门禁达标 | 正常 run/ladder PASS |
| `1` | 一般错误 | 参数错误、IO、`RemoteBuildMismatch`、`ClusterDeployFailed` |
| `2` | **fail-closed 门禁/护栏** | SLA 违规、样本无效（饱和）、`MissingApiToken`、transaction 传 steps、配置非法 |

CI 用退出码 2 阻断流水线；REST API 用 HTTP 412 表达同一语义。详见 [CLI 参考](03-cli-reference.md) §7。

---

## 1. 构建期

### `找不到 ngtcp2 库` / `找不到 ngtcp2 头文件`
- **根因**：HTTP/3 引擎链接 ngtcp2；同一二进制会一起链接，缺库即失败。
- **修复**（三选一，`build.zig` 配置期已打印）：
  1. 源码装默认前缀：`./configure --prefix=/usr/local --enable-static --disable-shared && sudo make install`
  2. `-Dngtcp2-lib=/path/to/libngtcp2.a`
  3. `sudo apt install libngtcp2-dev && zig build -Dstatic-ngtcp2=false`

### `找不到 OpenSSL 头文件（openssl/ssl.h）`
- **修复**：`sudo apt install libssl-dev`（Debian/Ubuntu）/ `sudo dnf install openssl-devel`（RHEL/Fedora）。

### 报告里 `git_sha: unknown`
- **非错误**：非 git 环境（tarball）构建读不到 `.git`，`detectGitSha` 诚实写 `unknown`，
  不回退伪时间戳。CI 用 `-Dgit-sha=<sha>` 显式注入。见 [已知限制](12-known-limitations.md) §7。

### `zig build test` 失败
- 先 `zig build` 确认依赖齐全；集成用例（`src/tests/integration_test.zig`）可能需本地回环服务。

---

## 2. 配置解析

| 报错 | 根因 | 修复 |
|:---|:---|:---|
| `error.InvalidPort` | `port`/`ports[]`/`agent_port` 越界 `1..65535` | 校正端口范围 |
| `error.InvalidGradient` | `ladder.gradients` 含 `<=0` | 去掉非正梯度 |
| `error.InvalidThreadCount` | `ladder.threads<=0` | 设 `>=1` |
| `error.InvalidStreamCount` | `ladder.streams<=0` | 设 `>=1` |
| `error.InvalidConcurrency` | `soak.concurrency<=0` | 设 `>=1` |
| TOML 解析失败 | 文件语法非法 / 超 1 MiB | 用 `zlbench init` 重生成对照 |
| `error.MissingArgumentValue` | 选项缺值（如 `-c` 后无数字） | 补齐参数值 |

字段全集见 [配置参考](13-config-reference.md)。

> **坑**：`cluster deploy -C zlbench.toml` 早期会把 `-C` 当成"要分发的二进制路径"。
> 现已在 `parseArgs` 把 `-C/--config` 从子参数摘干净——若仍异常，确认二进制路径不是 `-C`。

---

## 3. 运行期网络 / 地址

| 报错 | 根因 | 修复 |
|:---|:---|:---|
| `error.DnsResolutionFailed` | 主机名解析失败 | 用 IP，或检查 DNS；双栈用 `-4`/`-6` 固定族 |
| `error.InvalidTargetIp` / `error.InvalidBindIp` | 字面量非法或**绑定族与目标族不一致**（fail-closed） | `[::1]` 需配 `-6`；bind 与 target 同族 |
| `error.SocketCreationFailed` / `error.BindFailed` / `error.ListenFailed` | 权限/地址占用/端口不足 | 检查 `CAP_NET_*`、`ulimit -n`、源端口冲突 |
| `error.BindAddressTooLong` | bind 地址串超长 | 核对 `--bind`/`-b` 输入 |
| 大量 `errors_connect` / 超时 | 目标不可达、`--timeout` 过小、fd 耗尽 | 先 `doctor` 体检；调 `-t`/`--timeout`/fd 上限 |

---

## 4. 结论"看起来不对"

### QPS 远低于预期，且 `valid=false` / `validity_reason=client_*_saturated`
- **根因**：**发压机自己先撞墙**，测得的是"压机天花板"，样本被判无效（不是目标的锅）。
  判据：CPU 连续 2 区间 ≥98%×核数、softnet drop ≥1000/s、重传 ≥0.5%、fd ≥95% rlimit。
- **修复**：加发压核/降并发/多机 `-D`；见 [度量](07-metrics-measurement.md) §6。

### ladder 判定 `undetermined` / `inconclusive`
- **根因**：CI 半宽 > 25% 均值（噪声太大，n=2 尤甚），系统**拒绝硬报拐点**。
- **修复**：加大 `--repeat`（≥3）、延长 `duration_s`、稳定环境后重测。见 [度量](07-metrics-measurement.md) §7。

### 平均值还行但一抖就崩
- **根因**：只看总平均会掩盖抖动。**用 `--timeseries run.csv` 看区间 QPS/P99**，HTML 会画折线。

### 分布式没有 `--timeseries` / 没有饱和判定
- **非错误**：分布式各节点只做本地区间采样，`--timeseries` 与客户端饱和检测**自动跳过并告警**
  （宁缺毋滥）。分位聚合为**加权近似**。见 [分布式](06-distributed-cluster.md) §6。

---

## 5. HTTP/3

### `--h3 --verify-tls` 校验失败
- **根因**：证书链、主机名或系统根不匹配；ML-DSA-65 自签证书未提供 `--ca-file` 或未开 `--allow-mldsa`。
- **口径**：先确认 `--ca-file` 指向服务端证书/CA，再确认 `host` 与证书 CN/SAN 一致。见 [已知限制](12-known-limitations.md) §1。

### H3 `error.InvalidStaticIndex` / 解头失败
- **根因**：QPACK 仅覆盖静态表 + 客户端解码方向动态表；对端用了未实现特性即 fail-closed。
- **排查**：`scripts/h3_interop_smoke.sh` 对 aioquic 冒烟，逐条看解出的请求头。

---

## 6. 分布式 / 集群

| 症状 | 根因 | 修复 |
|:---|:---|:---|
| `error.NoClusterEndpoints` | `[cluster]` 无 hosts/generators 且无兜底 | 配 `hosts`/`generators` 或去 `-D` |
| `error.RemoteBuildMismatch`（退出码 1） | 分发前远端构建 sha 与本地不一致 | `cluster deploy` 重下发；或临时 `sha_check=false`（仅自证） |
| `error.ClusterDeployFailed` | 某节点 scp/ssh 失败 | 看该节点 stderr/exit；先停远端 agent/ui 再 deploy |
| `copied but remote sha256 unavailable` / `sha256 mismatch` → `deploy rejected` | 内容无法验证 | 修远端读权限/占用后重 deploy，绝不"假装一致" |
| ssh 卡住无返回 | sshd 挂死/远端卡 | `remote_exec` 已包 `timeout`；核对 `host_key_policy`（首次指纹需 `accept-new`/`yes`） |
| Agent `task/dispatch` 返回 **429** | `--max-tasks` 用满（不排队、不假装接受） | 加 `--max-tasks`（≤16）或加发压机 |

命令注入被拒（`target rejected: ...`）见 [安全](09-security.md) §4。

---

## 7. 控制面 / WebUI / systemd

| 症状 | 根因 | 修复 |
|:---|:---|:---|
| `ui`/`agent` 启动即 `error.MissingApiToken`（退出码 2） | 绑定非回环地址却未设令牌（刻意 fail-closed） | `export ZLBENCH_API_TOKEN=<token>` 后再 `--host` |
| POST `/api/*` 返回 **401** | 未带令牌或令牌不符 | 加 `Authorization: Bearer <token>` 或 `X-API-Token` |
| 派发返回 `target rejected: host not in ZLBENCH_TARGET_ALLOWLIST` | 白名单未含该目标 | 配 `ZLBENCH_TARGET_ALLOWLIST`（支持 `10.*`、`*` 等） |
| `target rejected: cloud metadata / link-local endpoint blocked` | 目标是 `169.254.*`/`fe80::/10`/`metadata` | **永远拒绝**，改目标 |
| 提交大 body 的作业失败 / 413 | 请求体超上限（显式 413，非截断） | 缩减 body；见 [安全](09-security.md) §5 |
| Jenkins/GitLab/Prometheus 解析导出失败 | 自由文本未转义（历史 bug） | 已修；回归由 `scripts/test_exporters.sh` 拦 |
| systemd 服务 `203/EXEC` | `ProtectHome=true` 跑指回 `/root` 的软链接 | 用实体 `/usr/local/bin/zlbench`（安装器优先复用） |
| env 文件权限过宽导致安装失败 | 含 token 的 env 必须 0600 | `chmod 600 /etc/zlbench/zlbench-*.env`；见 [部署](11-deployment.md) §3 |
| agent 重启后任务历史"没了" | 未配 `ZLBENCH_JOB_STORE` | 配落盘路径；非终态恢复为 FAILED 属正常（进程已退） |

---

## 8. FAQ

**Q：运行压测要装 Python/Shell 吗？**
A：不要。二进制自包含（静态链接 OpenSSL）。`scripts/`、`ci/` 仅测试/流水线用途，不参与运行时。见 [已知限制](12-known-limitations.md) §8。

**Q：默认并发/时长是多少？**
A：`-c 100`、`-d 10s`、GET、协议按 scheme/端口 auto。见 [快速上手](02-quickstart.md)。

**Q：怎么压 HTTPS/wss/grpcs 且校验证书？**
A：传 `--verify-tls`（默认关闭会告警）。H3 同样支持；ML-DSA 自签证书再加 `--ca-file` 与 `--allow-mldsa`。见 [安全](09-security.md) §7。

**Q：怎么让结论可复现/可追溯？**
A：报告自带 run_id + git_sha + CPU/内核/sysctl + 随机种子（`--seed`）。见 [度量](07-metrics-measurement.md) §8。

**Q：`zlbench transaction` 为什么不串联多步？**
A：当前是原型，多步未接执行引擎；传 `steps` 被 fail-closed 拒绝。见 [已知限制](12-known-limitations.md) §2。
