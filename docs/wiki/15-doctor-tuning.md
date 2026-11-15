# 15 · 环境诊断与内核调优（doctor）

`zlbench doctor` 对发压机做环境与硬件体检，输出 `PASSED / WARNINGS / FAILURES` 三态与
**可直接执行的修复建议**。分布式 `-D` 会对全集群节点并行执行。
实现见 `src/doctor/doctor.zig`。

> **为什么先跑 doctor**：压测里先撞墙的往往是发压机自己。doctor 帮你在读数前先确认
> 硬件/内核不是瓶颈——与运行期的[客户端饱和检测](07-metrics-measurement.md) §6 互为
> 事前预防 / 事后判定。

---

## 1. 用法

```bash
./zig-out/bin/zlbench doctor              # 本机体检
./zig-out/bin/zlbench doctor -D           # 全集群节点体检（配 [cluster]）
./zig-out/bin/zlbench doctor -i ens16f1   # 指定要诊断的网卡（iface）
./zig-out/bin/zlbench doctor --json       # 机器可读（category/name/value/status/recommendation）
```

---

## 2. 检查项一览（按类别）

| 类别 | 检查项 | 数据源 | 判级规则 → 建议 |
|:---|:---|:---|:---|
| **OS/Kernel** | Linux Kernel Version | `/proc` | 信息采集 |
| **CPU/NUMA** | Available CPU Cores | CPU 计数 | Worker 线程默认值参考 |
| **CPU/NUMA** | NUMA Topology | `/sys/devices/system/node/online` | 多 NUMA（含 `-`/`,`）→ WARN：`taskset/numactl` 把 zlbench/SUT 与 NIC 放同一 NUMA |
| **System Limits** | Max Open Files (`ulimit -n`) | `/proc/self/limits` | `<65536` **FAIL**；`<500000` WARN → `ulimit -n 1048576` 或改 `limits.conf`（支撑 C10k/C100k+） |
| **Memory/HugePages** | 2MB HugePages Allocated | `/sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages` | `=0` WARN → `sysctl -w vm.nr_hugepages=1024`（DPDK/AF_XDP 零拷贝） |
| **TCP Stack** | `tcp_tw_reuse` | `/proc/sys/net/ipv4/tcp_tw_reuse` | 非 `1`/`2` → WARN：`sysctl -w net.ipv4.tcp_tw_reuse=1`（快速回收 TIME_WAIT） |
| **TCP Stack** | `somaxconn` (listen backlog) | `/proc/sys/net/core/somaxconn` | `<4096` WARN → `sysctl -w net.core.somaxconn=65535`（防突发 SYN 丢） |
| **Network Interface** | `{iface}` MTU | `/sys/class/net/{iface}/mtu` | 信息采集 |
| **Network Interface** | `{iface}` Link Speed | `/sys/class/net/{iface}/speed` | `<10000`（<10GbE）WARN → 建议 10GbE+ NIC |
| **Network Interface** | `{iface}` NUMA Affinity | `/sys/class/net/{iface}/device/numa_node` | 信息采集（配合 CPU/NUMA 判亲和） |
| **Network Interface** | `{iface}` Driver Version | `.../device/driver/module/version` | P2-10 信息采集 |
| **Network Interface** | `{iface}` PCI Device ID | sysfs | 信息采集 |
| **GPU** | GPU card / NVIDIA GPU | `/proc/driver/nvidia` 等 | 信息采集（可选） |
| **eBPF/XDP** | bpf_fs Mount (`/sys/fs/bpf`) | `/proc/mounts` | 未挂载 WARN → `mount -t bpf bpf /sys/fs/bpf`（pin XDP redirect map） |

---

## 3. 输出结构

```
===================== ZLBench Environment & Hardware Doctor: [host] =====================
CATEGORY           | CHECK                       | VALUE                  | STATUS
--------------------|-----------------------------|------------------------|-------
System Limits       | Max Open Files (ulimit -n)  | 1024                   | FAIL
...
Doctor Verdict: X Passed | Y Warnings | Z Failures
>>> Recommended Remediation Actions:
  [*] [System Limits - Max Open Files (ulimit -n)]:
      -> Run 'ulimit -n 1048576' or edit /etc/security/limits.conf ...
```

`--json` 输出等价结构供 CI 消费。

---

## 4. 一键调优清单（把 WARN 清零）

> 以下为 doctor 建议的汇总；改 sysctl 是**全局且需 root**，请在受控发压机上执行。
> 建议先 `zlbench doctor` 看具体阈值，再按需应用。

```bash
# 文件句柄（C10k~C100k+ 必需）
ulimit -n 1048576
# 持久化：/etc/security/limits.conf 设 * soft/hard nofile 1048576

# 内核网络参数
sysctl -w net.core.somaxconn=65535
sysctl -w net.ipv4.tcp_tw_reuse=1

# 大页（仅 DPDK/AF_XDP 零拷贝场景需要）
sysctl -w vm.nr_hugepages=1024

# XDP/BPF map pinning
mount -t bpf bpf /sys/fs/bpf

# NUMA 亲和：把发压进程绑到网卡所在 NUMA 节点
numactl --cpunodebind=<nic_numa> --membind=<nic_numa> ./zig-out/bin/zlbench run ...
```

---

## 5. 与容量/并发场景的关系

- **C10k~C100k+（capacity）**：`ulimit -n` 必须到位，否则大量 `connect_failures` / fd 触顶；
  doctor 的 System Limits 项就是前置闸门。见 [场景编排](05-scenarios.md) §6。
- **高 BDP 链路**：若带宽×时延积大，单连接吞吐上不去，考虑 `--sock-buf <KB>` 调大 socket 缓冲。
  见 [CLI 参考](03-cli-reference.md) §2。
- **zlstack（AF_XDP/DPDK）**：HugePages 与 bpf_fs 是硬前提，见 `plugins/zlstack/README.md`。

---

## 6. 排障联动

doctor 全绿但结果仍差 → 大概率是**被测系统**瓶颈或**运行期**饱和：
看 `--json` 的 `valid` / `validity_reason` 与 `--timeseries`。见 [排障与 FAQ](14-troubleshooting-faq.md) §4。
