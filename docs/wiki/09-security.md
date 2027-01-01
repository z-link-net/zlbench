# 09 · 安全姿态

控制面护栏在 `src/security/guard.zig`，UI 与 Agent 的派发路径共用同一份校验实现。
`scripts/test_controlplane_security.sh` 覆盖这些行为，任一失败即非零退出。

## 1. 控制面绑定：默认回环

`zlbench ui` 与 `zlbench agent` 默认只监听 `127.0.0.1`（由 `isLoopbackBind(host)` 判定）；
`--host` 同时作用于 ui 与 agent，systemd 单元默认也是 `127.0.0.1`。

绑定非回环地址且未设置 `ZLBENCH_API_TOKEN` 时 **fail-closed 拒绝启动（退出码 2）**
（`webui.zig`/`agent.zig` 的 FATAL 分支）；仅当显式设置 `ZLBENCH_INSECURE_UNAUTH_BIND=1`
时才告警放行（此时 REST/Agent RPC 未鉴权开放，仅限可信内网）。ui 与 agent 的启动判定一致。

## 2. REST 鉴权：常量时间令牌比较

设置 `ZLBENCH_API_TOKEN` 后，以下请求必须携带下列请求头之一：
- 全部 POST 写操作端点；
- 敏感 GET：`/api/*`、`/metrics`、`/ws/realtime`、`/api/jobs/import`（`requiresAuthForGet`）；
- 无令牌时 `/api/status` 返回 `auth_required=true` 的受限状态（200），其余敏感 GET 返回 401。

```
Authorization: Bearer <token>
X-API-Token: <token>
```

比较由 `security/guard.zig::tokenEquals` 完成：按 `max(len)` 全量异或，长度差异折叠进结果，
不在首个不同字节处提前返回。不用 `std.mem.eql`，因为它遇到首个不同字节就返回，
逐字节爆破可借时序差完成。未配置令牌时 `authorized()` 直接放行，但非回环绑定已在启动阶段被 §1 拒绝/旁路门控。

## 2.1 主机 / 来源 / 内容类型访问控制（2026-12-20）

- **Host 校验**：受保护 GET 要求 `requestHostAllowed(req)`（Host 白名单/回环规则），否则 403；
  POST 先校验 Host 与同源（`sameOriginAllowed`），不匹配 403；
- **Content-Type 校验**：要求 JSON 的路径在 `requiresJsonContentType` 命中时校验
  `jsonContentTypeAllowed`，不匹配返回 415；
- **导入接口鉴权**：`GET /api/v1/jobs/import`（及 `/api/jobs/import`）会写入任务历史与持久化存储，
  与 POST 写端点一致要求令牌（401），`22af44f` 补齐。
- 这些检查在 `webui/routes_dispatch.zig` 统一入口执行，`webui/http_util.zig` 提供判定实现；
  `test_controlplane_security.sh` 覆盖 403/415/401 分支。

## 3. 压测目标白名单

`checkTarget(url, allowlist)` 返回 `Verdict`：`allowed` / `bad_scheme` /
`metadata_endpoint` / `not_allowlisted`。`parseTarget` 先拆出 scheme/host/port，
scheme 仅接受 `http` `https` `ws` `wss` `grpc` `grpcs`。

`ZLBENCH_TARGET_ALLOWLIST`（逗号分隔）的写法：

| 写法 | 匹配 |
|:---|:---|
| `host` | 该主机任意端口 |
| `host:port` | 精确端口 |
| `10.*` | 前缀通配 |
| `*` | 全部主机 |

未设置时不限制主机，元数据拦截照常生效：`isMetadataOrLinkLocal` 拒绝 `169.254.*`
（含 `169.254.169.254`）、`metadata.google.internal`、`metadata`、`fe80::/10` 与
`fd00:ec2::254`，且该判定在 `checkTarget` 里先于白名单执行，白名单写 `*` 也不放行。

UI（`jobs.zig`）与 Agent（`agent.zig`）派发前都走这道校验，拒绝原因原样回传
（`target rejected: ...`、`verdictName`），CI 日志能直接看出是 scheme、白名单还是
元数据地址的问题。

## 4. cluster 命令注入防护

ssh/scp 下发前，`remote_exec.zig::isSafeUrlForShell` 校验目标 URL：含 shell 元字符
即拒绝，判定失败按拒绝处理。SSH 主机密钥策略 `host_key_policy` 默认 `accept-new`
（`StrictHostKeyChecking=accept-new`，不再默认 `no`）。见 [分布式与集群](06-distributed-cluster.md) §4。

## 5. 任务体接收：413 上限

`proto/http_request.zig` 循环收齐分片（header 完整 + 按 Content-Length 补 body）。
超过请求缓冲上限时返回 `error.TooLarge`，控制面回 413 `Content Too Large`；
不截断也不扩容。控制面所有请求读取都走这个模块。

## 6. HTML 报表 XSS

`report/html.zig::escHtml` 对 `title`、`target_url` 等用户可控输入做 HTML 实体转义，
报表为自包含 HTML，不引用外部脚本。见 [报表与监控](08-reports-monitoring.md)。

## 7. TLS 证书校验：默认关闭

| 项 | 默认 | 说明 |
|:---|:---|:---|
| 证书校验 | 关（`SSL_VERIFY_NONE`） | 压测常针对自签名端点，运行前打印告警 |
| 开启方式 | `--verify-tls` | 证书链 + 系统根证书 + 主机名匹配 |
| H3 ML-DSA-65 | 关 | 需同时给 `--ca-file <pem>` 与 `--allow-mldsa` |

- `--verify-tls` 对 `https` / `wss` / `grpcs` 生效；HTTP/3 客户端复用 zlquic/zlcore
  的证书校验路径，同样生效。
- ML-DSA-65 自签、自签 CA 链或中间 CA 链缺任一参数即拒绝，不降级到不校验。
- 服务端下发 OCSP staple 时，H3 客户端校验 CertID、good/revoked/unknown 状态、有效期
  与 CA 签名；`--crl-file` 启用 CRL 吊销检查。WebUI 的 TLS 选项同样提供 CA file、
  Allow ML-DSA-65 与 CRL file，仅 HTTP/3 生效。见 [已知限制](12-known-limitations.md)。

## 8. systemd 部署的密钥放置

- 参数（含 token）只从 env 文件 `/etc/zlbench/zlbench-{ui,agent}.env` 读取，权限 0600；
  文件已存在但权限过宽时安装脚本直接失败退出。
- `ExecStart` 不带任何密钥：命令行可被 `ps` 与 `systemctl show` 读到。
- 单元启用 `ProtectSystem=full`、`PrivateTmp`、`NoNewPrivileges`，见 [长驻部署](11-deployment.md)。

## 9. Agent 并发额度

`--max-tasks` 默认 1，上限 16。槽位用满时 `task/dispatch` 返回 429，响应体带
`busy_tasks` 与 `max_tasks`，不排队、不返回“已受理”。调用方能从状态码区分被拒绝
和已进入执行。

## 安全默认值

| 项 | 默认 | 收紧方式 |
|:---|:---|:---|
| 控制面绑定 | 127.0.0.1 | 非回环且无 `ZLBENCH_API_TOKEN` 时拒绝启动（退出码 2）；仅 `ZLBENCH_INSECURE_UNAUTH_BIND=1` 可旁路 |
| API 鉴权 | 回环免令牌 | 设令牌后 POST 写端点 + 敏感 GET（`/api/*`、`/metrics`、`/ws/realtime`）与导入端点需 Bearer / X-API-Token（常量时间） |
| Host / 来源 / 类型 | POST 校验 Host+同源+JSON 类型 | 403/415；实现 `webui/http_util.zig` |
| SSH 主机密钥 | `accept-new` | 配置 `host_key_policy`（不再默认 `no`） |
| 目标白名单 | 空：不限主机，仍拦元数据 | `ZLBENCH_TARGET_ALLOWLIST` |
| TLS 校验 | 关，运行前告警 | `--verify-tls`；ML-DSA 自签加 `--ca-file` + `--allow-mldsa` |
| env 文件权限 | 安装器强制 0600 | 过宽即安装失败 |
| 元数据 / 链路本地 | 始终拒绝 | 不可放宽 |
