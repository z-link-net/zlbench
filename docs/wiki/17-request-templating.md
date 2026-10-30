# 17 · 动态请求模板与会话变量

zlbench 内置一个**零分配、fail-closed 的请求模板渲染引擎**（`src/scenarios/template.zig`），
用于在请求行/请求头/请求体中注入**每次变化**的动态值（UUID、时间戳、自增序号、上一步
响应提取的会话变量），支撑"登录 → 带 Token 的后续请求"这类会话级串联需求。

> **现状口径（重要）**：模板引擎与 JSON 字段提取已实现并被**单元测试**覆盖，
> 当前实际接线点在 [`transaction`](05-scenarios.md) 原型（把第一步响应里的 Token/UID
> 提取为会话变量，再渲染第二步请求）。标准 `run`/`ladder`/`soak` 的请求构造**尚未**
> 接入模板引擎——因此本文是"机制说明 + 用法范式"，而非"开箱即用的 CLI 开关"。
> 实验边界见 [已知限制](12-known-limitations.md) §2。

---

## 1. 组成（`template.zig`）

| 符号 | 作用 |
|:---|:---|
| `VariableContext` | 会话变量容器（固定容量，无堆分配） |
| `interpolateTemplate(ctx, template, out) !usize` | 扫描 `{{ ... }}` 占位符并渲染进 `out`，返回写入长度 |
| `generateUuidV4(out: *[36]u8)` | 生成 RFC 4122 v4 UUID 字符串 |

### `VariableContext` 容量与语义

- **最多 16 个键**；每个 key ≤ **32 字节**、value ≤ **128 字节**。
- `set(key, val)`：已存在则**覆盖**，否则追加；超长 key/val 用 `@min` **静默截断**
  到上限（不报错，注意别超过 32/128 边界以免截断）。
- `get(key) ?[]const u8`：命中返回值切片，否则返回 `null`。
- **`counter`**：`std.atomic.Value(u64)`，初值 **1**，`{{counter()}}` 每次 `fetchAdd(1)`
  取递增序号（并发安全，天然适合做请求序/幂等键）。

---

## 2. 支持的占位符

`interpolateTemplate` 只识别 `{{` 与 `}}` 之间的表达式，且**表达式必须完全匹配**：

| 语法 | 展开结果 | 说明 |
|:---|:---|:---|
| `{{uuid()}}` | 36 字符 UUID v4 | `RAND_bytes` 取随机数；失败回退到时间种子的 LCG（仍保证 `4`/变体位） |
| `{{timestamp_ms()}}` | 毫秒级时间戳十进制串 | `time.nanoTimestamp() / 1_000_000` |
| `{{counter()}}` | 自增序号十进制串 | 从 1 开始，原子递增 |
| `{{var.<key>}}` | 会话变量的值 | 未定义 → `error.UndefinedTemplateVariable` |

其它任何表达式 → `error.UnknownTemplateExpression`。

### 渲染错误（fail-closed）

| 错误 | 触发 |
|:---|:---|
| `error.BufferOverflow` | 输出缓冲 `out` 不足以容纳渲染结果（含单个占位符展开） |
| `error.UndefinedTemplateVariable` | `{{var.xxx}}` 的变量未在 `VariableContext` 中设置 |
| `error.UnknownTemplateExpression` | 占位符表达式不在上表支持集内 |

> **口径**：未定义变量与未知表达式**不会被静默吞成空串**，而是显式报错——避免"请求
> 看着发出去了、其实少了 Token"这类静默失败。这与 zlbench 整体的 fail-closed 一致，
> 见 [安全姿态](09-security.md)。

---

## 3. 用法范式（来自 `transaction.zig` 的真实接线）

会话级串联的标准套路：**第一步发请求 → 提取响应字段 → 写入 `VariableContext`
→ 用 `{{var.*}}` 渲染下一步请求**。

```zig
var ctx = tmpl.VariableContext{};

// ① 解析第一步响应，提取 token / uid 写入会话变量
var token_buf: [64]u8 = undefined;
if (extractJsonString(step1_resp, "token", &token_buf)) |tok| ctx.set("auth_token", tok);
var uid_buf: [64]u8 = undefined;
if (extractJsonString(step1_resp, "user_id", &uid_buf)) |uid| ctx.set("uid", uid);

// ② 第二步请求模板：引用上一步变量 + 动态 UUID/序号
const tmpl_req =
    "POST /api/v1/cart?uid={{var.uid}}&req={{uuid()}} HTTP/1.1\r\n" ++
    "Authorization: Bearer {{var.auth_token}}\r\n" ++
    "X-Seq: {{counter()}}\r\n\r\n";

var out: [256]u8 = undefined;
const n = try tmpl.interpolateTemplate(&ctx, tmpl_req, &out);
const req = out[0..n]; // 已展开为可直接发送的字节
```

要点：
- `extractJsonString(json, "key", &buf)`（`scenarios/transaction.zig`）做最小的 JSON
  字符串字段提取，返回切片或 `null`。
- 渲染是**纯函数式**的：给定 `ctx` + `template` + `out`，不分配内存；调用方负责提供
  足够大的 `out`（否则 `BufferOverflow`）。
- `counter` 在 `ctx` 内共享，多请求并发渲染时序号不重复。

---

## 4. 注意事项

- **输出缓冲要留足**：一个 `{{uuid()}}` 就占 36 字节；模板越长越要预留。建议 `out`
  按"模板长度 + 36×占位符数"估算。
- **变量会被截断**：value 上限 128 字节，长 JWT/大字段会静默截断——必要时只用前缀或
  改存哈希。
- **不是通用模板语言**：没有条件、循环、运算、函数参数；只做线性字符串替换。
- **目前非 CLI 可配**：不通过 `zlbench.toml`/命令行开关开启，仅在被代码接线处
  （现为 `transaction` 原型）生效。要在普通场景使用，需在请求构造路径显式集成分步
  渲染。

---

## 相关页面

- 场景编排（`transaction` 原型） → [场景编排](05-scenarios.md) §8
- 事务链现状与边界 → [已知限制与实验特性](12-known-limitations.md) §2
- 协议引擎（请求如何被编码发送） → [协议引擎](04-protocols.md)
- 扩展/二次开发（如何把模板接入普通场景） → [开发、构建与测试](18-development-testing.md)
- 术语（fail-closed 等） → [术语表](16-glossary.md)
