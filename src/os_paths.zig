//! 操作系统接口路径与系统工具的单一真源。
//!
//! 这些字符串属于 OS/内核接口（/proc、/sys、标准系统二进制），不是业务默认值：
//! 集中在此便于审计与替换，业务模块不再各自散落字面量。运行期临时目录/部署路径
//! 仍应由配置或调用方决定，本文件只固定稳定的系统约定。

pub const proc_sys_kernel_osrelease = "/proc/sys/kernel/osrelease"; // allow-hardcoded: Linux 内核版本接口
pub const proc_sys_kernel_hostname = "/proc/sys/kernel/hostname"; // allow-hardcoded: Linux 主机名接口
pub const proc_sys_net_core_somaxconn = "/proc/sys/net/core/somaxconn"; // allow-hardcoded: Linux TCP 调优接口
pub const proc_sys_net_core_netdev_max_backlog = "/proc/sys/net/core/netdev_max_backlog"; // allow-hardcoded: Linux TCP 调优接口
pub const proc_sys_net_core_rmem_max = "/proc/sys/net/core/rmem_max"; // allow-hardcoded: Linux 套接字缓冲接口
pub const proc_sys_net_core_wmem_max = "/proc/sys/net/core/wmem_max"; // allow-hardcoded: Linux 套接字缓冲接口
pub const proc_sys_net_ipv4_tcp_tw_reuse = "/proc/sys/net/ipv4/tcp_tw_reuse"; // allow-hardcoded: Linux TCP 调优接口
pub const proc_sys_net_ipv4_tcp_max_syn_backlog = "/proc/sys/net/ipv4/tcp_max_syn_backlog"; // allow-hardcoded: Linux TCP 调优接口
pub const proc_sys_net_ipv4_ip_local_port_range = "/proc/sys/net/ipv4/ip_local_port_range"; // allow-hardcoded: Linux TCP 调优接口

pub const proc_self_limits = "/proc/self/limits"; // allow-hardcoded: 进程 rlimit 接口
pub const proc_self_exe = "/proc/self/exe"; // allow-hardcoded: 进程可执行路径接口
pub const proc_self_status = "/proc/self/status"; // allow-hardcoded: 进程状态接口
pub const proc_self_stat = "/proc/self/stat"; // allow-hardcoded: 进程 CPU 统计接口
pub const proc_self_fd_dir = "/proc/self/fd"; // allow-hardcoded: 进程打开文件描述符接口
pub const proc_cpuinfo = "/proc/cpuinfo"; // allow-hardcoded: CPU 信息接口
pub const proc_meminfo = "/proc/meminfo"; // allow-hardcoded: 内存信息接口
pub const proc_mounts = "/proc/mounts"; // allow-hardcoded: 挂载表接口
pub const proc_net_softnet_stat = "/proc/net/softnet_stat"; // allow-hardcoded: 网络软中断统计接口
pub const proc_net_snmp = "/proc/net/snmp"; // allow-hardcoded: SNMP 网络统计接口

pub const sys_devices_system_node_online = "/sys/devices/system/node/online"; // allow-hardcoded: NUMA 拓扑接口
pub const sys_kernel_mm_hugepages_2mb = "/sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages"; // allow-hardcoded: HugePages 接口
pub const sys_fs_bpf = "/sys/fs/bpf"; // allow-hardcoded: bpffs 挂载点

pub const sys_class_net_mtu_fmt = "/sys/class/net/{s}/mtu"; // allow-hardcoded: 网卡 MTU 接口
pub const sys_class_net_speed_fmt = "/sys/class/net/{s}/speed"; // allow-hardcoded: 网卡速率接口
pub const sys_class_net_numa_fmt = "/sys/class/net/{s}/device/numa_node"; // allow-hardcoded: 网卡 NUMA 接口
pub const sys_class_net_driver_version_fmt = "/sys/class/net/{s}/device/driver/module/version"; // allow-hardcoded: 网卡驱动版本接口
pub const sys_class_net_uevent_fmt = "/sys/class/net/{s}/device/uevent"; // allow-hardcoded: 网卡设备信息接口
pub const sys_class_drm_card_uevent_fmt = "/sys/class/drm/card{d}/device/uevent"; // allow-hardcoded: DRM/GPU 设备信息接口
pub const proc_pid_fd_fmt = "/proc/{d}/fd/{d}"; // allow-hardcoded: 进程 fd 路径接口

pub const tmp_agent_sample_template = "/tmp/zlbench-agent-sample-XXXXXX"; // allow-hardcoded: 采样 spool 的 mkostemp 模板（创建后即 unlink）
pub const tmp_jobs_fmt = "/tmp/zlbench-jobs-{s}-{d}.jsonl"; // allow-hardcoded: 未配置持久目录时的运行期临时任务日志

pub const bin_sh = "/bin/sh"; // allow-hardcoded: POSIX shell 标准路径
pub const bin_ssh = "/usr/bin/ssh"; // allow-hardcoded: OpenSSH 标准路径
pub const bin_scp = "/usr/bin/scp"; // allow-hardcoded: OpenSSH 标准路径
pub const bin_sha256sum = "/usr/bin/sha256sum"; // allow-hardcoded: coreutils 标准路径
