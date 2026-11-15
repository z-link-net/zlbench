# 02 · 快速上手

从零到跑通第一次压测。全程只需 Zig 工具链 + 系统库，**无 Python/Shell 运行时依赖**。

---

## 1. 环境准备

### 必需

| 组件 | 版本 | 用途 |
|:---|:---|:---|
| Zig | `0.16.0` | 编译器与构建系统（`minimum_zig_version`） |
| OpenSSL 3.x | `libssl` / `libcrypto` 头文件+库 | H1/H2/WebSocket/gRPC 的 TLS |

安装 OpenSSL 开发包：

```bash
sudo apt install libssl-dev        # Debian/Ubuntu
sudo dnf install openssl-devel     # RHEL/Fedora
```

### 仅 HTTP/3 需要

HTTP/3 (QUIC) 引擎链接 **ngtcp2**。若不需要 H3，可忽略——但注意同一二进制会一起链接，
所以编译 H3 支持时 ngtcp2 必须存在。三选一：

```bash
# 1) 源码装到默认前缀
./configure --prefix=/usr/local --enable-static --disable-shared && sudo make install

# 2) 指定现成库
zig build -Dngtcp2-lib=/path/to/libngtcp2.a

# 3) 用发行版包
sudo apt install libngtcp2-dev && zig build -Dstatic-ngtcp2=false
```

> 缺依赖时 `build.zig` 会在配置期打印明确提示与上述三种修法，而不是链接期的天书。

### 仓库内依赖

`build.zig.zon` 声明两个**同级目录**依赖（无需网络拉取）：

- `zlcore` → `../zlcore`（POSIX 后端）
- `zlquic` → `../zlquic`（hybrid QUIC 引擎）

确保这些仓库与 `zlbench` 在同一父目录下检出。

---

## 2. 编译

```bash
cd zlbench

# 调试编译
zig build

# 高性能发布构建（极力推荐）
zig build -Doptimize=ReleaseFast

# 可选：显式注入版本与 git sha（CI 里常用，便于报告可追溯到具体提交）
zig build -Doptimize=ReleaseFast -Dversion=0.5.0 -Dgit-sha=<sha>
```

产物在 `zig-out/bin/zlbench`，运行该构建产物：

```bash
./zig-out/bin/zlbench version            # 或 zlbench --version / -V
```

---

## 3. 验证测试

```bash
# 全量单元 + 集成（内联 test 块）
zig build test --summary all
```

CI 门禁脚本（`scripts/`，纯测试用途，不参与运行时）另见 [已知限制](12-known-limitations.md)
与仓库 `README.md`；核心几条：

| 脚本 | 作用 |
|:---|:---|
| `test_cli_gate.py` | CLI/JSON 正确性 fail-closed 门禁（本地回环 fixture） |
| `test_integration.sh` | HTTP/2 端到端硬性门禁（nginx TLS）；H3 实验性不纳入 |
| `test_h1_keepalive_close.sh` | HTTP/1.1 服务端收链回归 |
| `test_controlplane_security.sh` | 控制面安全门禁（绑定/令牌/目标/落盘/分层护栏） |
| `test_exporters.sh` | 导出器解析门禁（`--csv/--junit/--prom` 经真实解析器回环） |
| `test_release_smoke.sh` | Release 冒烟门禁（ReleaseFast 独立 prefix 复跑） |

---

## 4. 第一次压测

```bash
# 基础极速压测（默认 GET、并发 100、时长 10s）
./zig-out/bin/zlbench http://192.168.2.148:8080/

# 指定并发与时长，输出分位延迟表 + JSON
./zig-out/bin/zlbench run -c 512 -d 30s --latency --json http://127.0.0.1:8080/

# 导出区间时序（每秒 QPS/P50/P99/RSS/fd/CPU），供画图或对账
./zig-out/bin/zlbench run -c 512 -d 60s --timeseries run.csv http://127.0.0.1:8080/

# 选协议：HTTP/2，每连接 20 并发流
./zig-out/bin/zlbench run --h2 -c 100 -s 20 http://127.0.0.1:8080/

# POST 带 body 与自定义头
./zig-out/bin/zlbench run -X POST --data '{"k":"v"}' -H 'Content-Type: application/json' \
  http://127.0.0.1:8080/api
```

---

## 5. 场景样例

```bash
# 自动化并发阶梯扫描 + SLA 门禁（每档默认 repeat=3，输出 mean ± 95%CI）
./zig-out/bin/zlbench ladder -g 5000,10000,20000 http://192.168.2.148:8080/

# 长期稳定性浸泡
./zig-out/bin/zlbench soak -c 10000 -d 1h --interval 60s http://192.168.2.148:8080/

# 自适应容量拐点发现与安全熔断
./zig-out/bin/zlbench adaptive --max-concurrency 50000 http://192.168.2.148:8080/

# C10k~C100k+ 连接容量分级验证
./zig-out/bin/zlbench capacity -c 10000 http://192.168.2.148:8080/

# 全节点硬件与内核环境体检
./zig-out/bin/zlbench doctor
```

各场景详解见 [场景编排](05-scenarios.md)。

---

## 6. 用配置文件驱动

```bash
# 生成交互式配置模板
./zig-out/bin/zlbench init -o zlbench.toml

# 用 TOML 配置跑（target/cluster/ladder/soak/sla/baseline 全声明式）
./zig-out/bin/zlbench run -C zlbench.toml
./zig-out/bin/zlbench ladder -C zlbench.toml
```

配置字段详解见 [CLI 参考](03-cli-reference.md) §配置 与仓库根 `zlbench.toml.example`。

---

## 7. 启动 Web 控制台与 CI/CD API

```bash
# 默认只监听回环 127.0.0.1（安全：无令牌时不可能把发压机暴露到网络）
./zig-out/bin/zlbench ui --port 8091

# 跨机/CI 访问：必须先设令牌，否则绑定非回环地址会直接拒绝启动（退出码 2）
ZLBENCH_API_TOKEN=<token> ./zig-out/bin/zlbench ui --port 8091 --host 0.0.0.0
```

浏览器打开 `http://<host>:8091/` 即可看到实时大屏。REST API 与门禁集成见
[CI/CD 门禁集成](10-cicd-integration.md) 与 [安全姿态](09-security.md)。

---

## 8. 生成报表

压测完成后可一键生成多模态报表：

```bash
./zig-out/bin/zlbench report result.json --html report.html
./zig-out/bin/zlbench report result.json --prom metrics.prom
./zig-out/bin/zlbench report result.json --md summary.md
./zig-out/bin/zlbench report --grafana-dashboard > dashboard.json
```

详见 [报表与监控生态](08-reports-monitoring.md)。

---

## 下一步

- 搞清每个参数 → [CLI 参考](03-cli-reference.md)
- 分布式发压 → [分布式与集群](06-distributed-cluster.md)
- 为什么结论可信 → [度量与测量严谨性](07-metrics-measurement.md)
- 哪些能力是实验性的 → [已知限制与实验特性](12-known-limitations.md)
