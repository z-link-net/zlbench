# ZLStack Kernel-Bypass Protocol Stack Plugin

This plugin enables deep hardware and protocol acceleration diagnostics for **zlstack** (AF_XDP / DPDK user-mode zero-copy stack).

## Features
- Hardware RSS Toeplitz hash distribution inspection
- XSK Zero-Copy UMEM ring buffer watermark verification
- Kernel bypass port reservation (`bpftool map dump name xdp_ports`)
- UDS control plane registration & shared memory pipeline health
