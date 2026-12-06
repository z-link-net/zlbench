# 09 · 安全姿态

zlbench 是一台"能对外发压"的执行器，控制面一旦裸露就是风险。安全护栏集中在
`src/security/guard.zig`，UI 与 Agent 的派发路径**共用同一道校验**（策略只在代码里实现一次）。
门禁由 `scripts/test_controlplane_security.sh` 覆盖（fail-closed）。

---

## 1. 控制面绑定：默认回环 + fail-closed

`zlbench ui` 与 `zlbench agent` **默认只监听 `127.0.0.1`**。

- `isLoopbackBind(host)` 判定绑定地址是否回环。
- 显式 `--host` 绑定**非回环地址**却**未设置** `ZLBENCH_API_TOKEN` 时：**启动即拒绝
  （`error.MissingApiToken` → 退出码 2）**，并打印补偿动作。
- 理由：把一台能对外发压的机器裸露给整个网络，代价远高于一次启动失败。不再是"告警后裸奔"。
- `--host` 同时作用于 ui 与 agent；systemd 单元默认也是 `127.0.0.1`。

---

## 2. REST API 鉴权：常量时间令牌比较

设置 `ZLBENCH_API_TOKEN` 后，所有写操作端点要求：

```
Authorization: Bearer <token>
或
X-API-Token: <token>
```

- 比较用 `security::tokenEquals`，**常量时间**：`std.mem.eql` 在首个不同字节处返回，
  会泄漏时序；`tokenEquals` 逐字节全量比对，避免逐字节爆破的时序侧信道。
- 与长度无关的判定：长度不同也走完整比对，不提前返回。
- 未配置令牌时仅回环可达（见 §1）。

---

## 3. 压测目标白名单（SSRF 防护）

`checkTarget(url, allowlist)` 返回 `Verdict`：`allowed` / `bad_scheme` /
`metadata_endpoint` / `not_allowlisted`。

- **`ZLBENCH_TARGET_ALLOWLIST`**（逗号分隔）收敛可派发目标，支持：
  - `host`（任意端口）
  - `host:port`（精确端口）
  - `10.*` 前缀通配
  - `*`（全允许）
  - 空 allowlist = 不限制主机（但仍拦元数据，见下）。
- **元数据/链路本地地址永远拒绝**（无论白名单如何配）：
  `isMetadataOrLinkLocal` 拦截 `169.254.*`（云元数据 `169.254.169.254`）、
  `metadata.google.internal`、`metadata`、`fe80::/10`（IPv6 链路本地）。
- UI（`jobs.zig`）与 Agent（`agent.zig`）派发路径都过这道校验，**拒绝原因原样回传**
  （`target rejected: ...` / `verdictName`），CI 日志可直接定位配置错误。

---

## 4. 分布式编排命令注入防护

`cluster` ssh/scp 下发前对目标 URL 做白名单校验（`remote_exec.zig::isSafeUrlForShell`），
拒绝含 shell 元字符的输入，**fail-closed 阻断注入**。详见
[分布式与集群](06-distributed-cluster.md) §4。

---

## 5. 任务体接收：显式上限 413

`proto/http_request.zig` 循环收齐分片（header 完整 + 按 Content-Length 补 body），
超过上限**显式返回 413**，而不是截断或内存膨胀。控制面请求读取统一走此模块。

---

## 6. HTML 报表 XSS 防护

`report/html.zig::escHtml` 对 `title` / `target_url` 等用户可控输入做 HTML 实体转义，
生成的自包含 HTML 不会被注入脚本。详见 [报表与监控生态](08-reports-monitoring.md)。

---

## 7. TLS 证书校验（默认关闭，opt-in）

- 压测常针对自签名测试端点，默认 `SSL_VERIFY_NONE`；未启用校验时运行前打印明确告警。
- 对 `https` / `wss` / `grpcs` 目标传 `--verify-tls` 即启用**证书链校验 + 系统根证书 +
  主机名匹配**；HTTP/3 客户端复用 zlquic/zlcore 的证书校验路径，同样生效。
- HTTP/3 实验性 ML-DSA-65 证书（自签、自签 CA 链或中间 CA 链）还需 `--ca-file <pem>`
  与 `--allow-mldsa`；缺少任一参数即 fail-closed 拒绝。若服务端下发 OCSP staple，
  H3 客户端会校验 CertID、good/revoked/unknown 状态、有效期与 CA 签名；
  `--crl-file` 可启用 CRL 吊销检查。WebUI 的 TLS 选项同样提供 CA file、
  Allow ML-DSA-65 与 CRL file，仅 HTTP/3 生效。见 [已知限制](12-known-limitations.md)。

---

## 8. systemd 长驻部署的密钥卫生

- 参数（含 token）只能落在 **env 文件** `/etc/zlbench/zlbench-{ui,agent}.env`，
  权限强制 **0600**；已存在但权限过宽时安装**直接失败退出**（里面会有 token）。
- `ExecStart` 上**不出现任何密钥**（命令行会被 `ps` / `systemctl show` 读到）。
- 单元带 `ProtectSystem=full` / `PrivateTmp` / `NoNewPrivileges` 硬化。
详见 [长驻部署](11-deployment.md)。

---

## 9. Agent 并发额度（防过载伪装）

`--max-tasks`（默认 1，上限 16）用满时 `task/dispatch` 返回 **429**（带
`busy_tasks`/`max_tasks`），**不排队、不假装接受**——避免任务被静默丢弃却对外显示"已受理"。

---

## 安全默认值速查

| 项 | 默认 | 收紧方式 |
|:---|:---|:---|
| 控制面绑定 | 127.0.0.1 | 非回环需 `ZLBENCH_API_TOKEN`，否则拒启 |
| API 鉴权 | 回环免令牌 | 设令牌后写操作需 Bearer/X-API-Token（常量时间） |
| 目标白名单 | 空=限主机，仍拦元数据 | `ZLBENCH_TARGET_ALLOWLIST` |
| TLS 校验 | 关（告警） | `--verify-tls`；ML-DSA 自签加 `--ca-file` + `--allow-mldsa` |
| env 文件权限 | 安装器强制 0600 | 过宽即安装失败 |
| 元数据/链路本地 | 永远拒绝 | 不可放宽 |
