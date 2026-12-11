# 15 · 环境诊断与内核调优

`zlbench doctor` 检查发压机的环境与硬件，每项输出 `PASSED / WARNINGS / FAILURES` 三态，
WARN/FAIL 项附带可直接执行的修复命令。分布式 `-D` 对全集群节点并行执行。实现见
`src/doctor/doctor.zig`。

压测里先撞墙的往往是发压机本身，doctor 在读数前确认硬件与内核不是瓶颈；运行期的判定
见[客户端饱和检测](07-metrics-measurement.md) §6。两者是事前预防与事后判定的关系。

## 1. 用法

```bash
./zig-out/bin/zlbench doctor              # 本机体检
./zig-out/bin/zlbench doctor -D           # 全集群节点体检（配 [cluster]）
./zig-out/bin/zlbench doctor -i ens16f1   # 指定诊断的网卡（-i / --iface）
./zig-out/bin/zlbench doctor --json       # 机器可读（category/name/value/status/recommendation）
```

## 2. 检查项

| 类别 | 检查项 | 数据源 | 判级 / 处理 |
|:---|:---|:---|:---|
| OS/Kernel | Linux Kernel Version | `/proc` | 仅采集 |
| CPU/NUMA | Available CPU Cores | CPU 计数 | 仅采集，作 Worker 线程默认值的参考 |
| CPU/NUMA | NUMA Topology | `/sys/devices/system/node/online` | 多 NUMA（含 `-`/`,`）→ WARN：用 `taskset/numactl` 把 zlbench 与 SUT 放到 NIC 同一 NUMA |
| System Limits | Max Open Files (`ulimit -n`) | `/proc/self/limits` | `<65536` FAIL；`<500000` WARN → `ulimit -n 1048576` 或改 `limits.conf`（C10k/C100k+ 需要） |
| Memory/HugePages | 2MB HugePages Allocated | `/sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages` | `=0` WARN → `sysctl -w vm.nr_hugepages=1024`（DPDK/AF_XDP 零拷贝） |
| TCP Stack | `tcp_tw_reuse` | `/proc/sys/net/ipv4/tcp_tw_reuse` | 非 `1`/`2` → WARN：`sysctl -w net.ipv4.tcp_tw_reuse=1`（回收 TIME_WAIT） |
| TCP Stack | `somaxconn` (listen backlog) | `/proc/sys/net/core/somaxconn` | `<4096` WARN → `sysctl -w net.core.somaxconn=65535`（防突发 SYN 丢弃） |
| Network Interface | `{iface}` MTU | `/sys/class/net/{iface}/mtu` | 仅采集 |
| Network Interface | `{iface}` Link Speed | `/sys/class/net/{iface}/speed` | `<10000`（<10GbE）WARN → 建议 10GbE+ NIC |
| Network Interface | `{iface}` NUMA Affinity | `/sys/class/net/{iface}/device/numa_node` | 仅采集（配合 CPU/NUMA 判亲和） |
| Network Interface | `{iface}` Driver Version | `.../device/driver/module/version` | P2-10 加入，仅采集 |
| Network Interface | `{iface}` PCI Device ID | sysfs | 仅采集 |
| GPU | GPU card / NVIDIA GPU | `/proc/driver/nvidia` 等 | 仅采集（可选） |
| eBPF/XDP | bpf_fs Mount (`/sys/fs/bpf`) | `/proc/mounts` | 未挂载 WARN → `mount -t bpf bpf /sys/fs/bpf`（pin XDP redirect map） |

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

`--json` 输出同一结构，供 CI 消费。

## 4. WARN 项的修复命令

`sysctl` 改动是全局的、需要 root，只在受控发压机上执行。先跑 `zlbench doctor` 看具体阈值，
再按需应用：

```bash
# 文件句柄（C10k~C100k+ 需要）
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

## 5. 与容量/并发场景的关系

- C10k~C100k+（`capacity`）：`ulimit -n` 不到位会出现大量 `connect_failures` 或 fd 触顶，
  doctor 的 System Limits 项是这一档的前置闸门。见 [场景编排](05-scenarios.md) §6。
- 高 BDP 链路：带宽×时延积大时单连接吞吐上不去，用 `--sock-buf <KB>` 放大 socket 缓冲。
  见 [CLI 参考](03-cli-reference.md) §2。
- zlstack（AF_XDP/DPDK）：HugePages 与 bpf_fs 是硬前提，见 `plugins/zlstack/README.md`。

## 6. 排障联动

doctor 全绿而结果仍差，先看被测系统瓶颈，再看运行期饱和：查 `--json` 的 `valid` /
`validity_reason` 与 `--timeseries`。见 [排障与 FAQ](14-troubleshooting-faq.md) §4。
