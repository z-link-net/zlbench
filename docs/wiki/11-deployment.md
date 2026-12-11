# 11 · 长驻部署（systemd）

发压机上的 `agent` 与控制机上的 `ui` 是长驻进程，生命周期交给 systemd，日志交给 journald。
相关文件在 `scripts/systemd/` 与 `scripts/install_zlbench_units.sh`。

## 1. 安装

```bash
# 控制机（网关 + 控制台）
sudo bash scripts/install_zlbench_units.sh --component both

# 发压机（只装 agent，先不 enable/start）
sudo bash scripts/install_zlbench_units.sh --component agent --no-start
```

安装器参数：

| 参数 | 默认 | 说明 |
|:---|:---|:---|
| `--component ui\|agent\|both` | `both` | 装哪个服务 |
| `--bin <path>` | `./zig-out/bin/zlbench` | zlbench 二进制来源 |
| `--no-start` | — | 只装单元，不 enable/start |

fail-closed：非 root、无 systemd、二进制缺失或不可读、env 文件权限过宽，任一项直接退出 1。

## 2. 两个单元

| 单元 | 角色 | 默认端口 | ExecStart |
|:---|:---|:---|:---|
| `zlbench-agent.service` | 数据面发压 runner | 9091 | `zlbench agent --host … --port …` |
| `zlbench-ui.service` | 控制台 + 门禁网关 | 8091 | `zlbench ui …` |

均以 `User=zlbench` / `Group=zlbench` 运行，`Type=simple`。

## 3. 参数只能落在 env 文件

- env 文件是 `/etc/zlbench/zlbench-{ui,agent}.env`，安装器从 `scripts/systemd/*.env.example`
  用 `install -m 0600` 生成，权限强制 0600。
- 目标 env 文件已存在但权限过宽时，安装直接失败退出：文件里有 token，权限过宽等于让本机
  所有用户都能读到。
- 单元里 `Environment=` 给默认值（回环 `127.0.0.1` + 端口），`EnvironmentFile=-` 紧随其后
  用于覆盖；`ExecStart` 上不出现任何密钥，因为命令行会被 `ps` / `systemctl show` 读到。

关键 env 变量：

| 变量 | 用途 |
|:---|:---|
| `ZLBENCH_AGENT_HOST` / `ZLBENCH_AGENT_PORT` | agent 绑定地址/端口 |
| `ZLBENCH_API_TOKEN` | 控制面令牌（跨机必须） |
| `ZLBENCH_TARGET_ALLOWLIST` | 目标白名单 |
| `ZLBENCH_JOB_STORE` | 任务历史落盘（重启不丢） |

## 4. 默认回环与 fail-closed 一致性

单元默认 `127.0.0.1`。跨机互联要显式改 `ZLBENCH_AGENT_HOST` 并配 `ZLBENCH_API_TOKEN`，
否则进程自身 fail-closed 起不来（非回环 + 无令牌 → 退出码 2）。这条策略只在代码里实现
一次，单元不复制它，避免"单元放宽了但代码仍拦"的口径分裂。见 [安全](09-security.md)。

## 5. 状态持久与硬化

- `StateDirectory` + `WorkingDirectory=/var/lib/zlbench-{ui,agent}`：报表与任务历史落在状态
  目录，重启不丢；`StateDirectory` 保证该目录可写。
- 硬化项：`ProtectSystem=full`、`ProtectHome=true`、`PrivateTmp=true`、`NoNewPrivileges=true`、
  `LimitNOFILE=65535`。配置成这套硬化项后，agent 仍能正常派生 engine 子进程出指标。

## 6. 停机语义

- `KillSignal=SIGTERM` + `TimeoutStopSec=30`。
- agent 收到信号不是立刻退：给每个在跑任务槽打停止标记，有界排空（8s 预算，每 100ms 检查一次），线程在 tick 点
  落终态、输出部分报表。
- 日志写"已通知 N 个在跑任务收尾（未排空 M 个）"：M>0 才是真丢数据，不要当正常退出。
- `Restart=on-failure` + `RestartSec=3` 崩溃后重启；重启时 `job_store.zig` 回放恢复历史，
  非终态任务落成 FAILED。

## 7. 二进制位置

单元写死 `/usr/local/bin/zlbench`，与 `cluster deploy` 下发的实体文件一致。用
`ProtectHome=true` 的服务去跑一个指回 `/root` 的软链接会被判 `203/EXEC`，安装器因此优先
复用已存在的 `/usr/local/bin/zlbench`，只在缺失时才从 `--bin` 拷贝。

## 8. 运维速查

```bash
journalctl -u zlbench-agent -f        # 实时看 agent 日志
systemctl status zlbench-agent        # 状态
systemctl edit zlbench-agent          # 生成 drop-in 改参数
# 或编辑 /etc/zlbench/zlbench-agent.env 后：
sudo systemctl restart zlbench-agent
```

分布式集群的部署与 T0 屏障见 [分布式与集群](06-distributed-cluster.md)。
