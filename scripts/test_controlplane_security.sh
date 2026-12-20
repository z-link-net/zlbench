#!/usr/bin/env bash
# 控制面安全门禁（b5f/b5g）——fail-closed，任一断言不成立即退出 1。
#
# 覆盖 1~4 类运行时风险（都是"静默放行会造成真实事故"的那种）：
#   1. 绑定面：非回环绑定 + 无令牌 = 拒绝启动（退出码 2），不是只告警。
#   2. 鉴权面：配了令牌后，缺头/错令牌一律 401。
#   3. 目标面：云元数据/链路本地地址永远 400；白名单外主机 400 且回传原因。
#   4. 环境面：白名单生效时，登记的 host:port 仍可正常提交（不能把门禁做成全禁）。
#
# 5..8 节是"能力被藏起来/回归被静默放行"那一类结构性护栏：
#   5. 收口项：分片收齐、必填目标、分发前 sha 门、SIGTERM 优雅退出、引号单一来源。
#   6. systemd：单元可 verify、env 命名与安装器一致、默认值不被 Environment= 反向覆盖。
#   7. 任务历史：异步 job 落盘 + 重启恢复 + 事件流按 job_id 归并 + agent 并发额度显式 429。
#   8. webui 分层：拆分不被回退、单文件不重新膨胀、依赖方向不反转、死 import、测试图挂载。
#
# 用法：bash scripts/test_controlplane_security.sh [binary]
#   默认 binary = ./zig-out/bin/zlbench
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BIN="${1:-./zig-out/bin/zlbench}"
PORT="${ZLBENCH_SEC_TEST_PORT:-18093}"
BASE="http://127.0.0.1:${PORT}"
TOKEN="gate-token-$$"
CHECKS=0
FAILS=0
SERVER_PID=""

say() { printf '%s\n' "$*"; }

pass() {
  CHECKS=$((CHECKS + 1))
  printf '  [PASS] %s\n' "$*"
}

fail() {
  CHECKS=$((CHECKS + 1))
  FAILS=$((FAILS + 1))
  printf '  [FAIL] %s\n' "$*"
}

cleanup() {
  if [ -n "${SERVER_PID}" ] && kill -0 "${SERVER_PID}" 2>/dev/null; then
    kill "${SERVER_PID}" 2>/dev/null || true
    wait "${SERVER_PID}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

if [ ! -x "${BIN}" ]; then
  say "FATAL: 找不到可执行文件 ${BIN}（先 zig build）"
  exit 1
fi

say "=== 控制面安全门禁: ${BIN} ==="

# ---------------------------------------------------------------------------
# 1. 绑定面：非回环 + 无令牌 = 拒绝启动（退出码 2），不是只告警
# ---------------------------------------------------------------------------
say "[1/8] 非回环绑定在无令牌时拒绝启动（fail-closed）"

for cmd in ui agent; do
  out=$(timeout 2 "${BIN}" "${cmd}" --host 0.0.0.0 --port "$((PORT + 1))" 2>&1)
  rc=$?
  if [ "${rc}" -eq 2 ]; then
    pass "${cmd}: 非回环无令牌拒绝启动（退出码 2）"
  else
    fail "${cmd}: 期望退出码 2，实际 ${rc}: ${out}"
  fi
  if printf '%s' "${out}" | grep -q 'ZLBENCH_API_TOKEN'; then
    pass "${cmd}: 拒绝原因提到 ZLBENCH_API_TOKEN"
  else
    fail "${cmd}: 拒绝原因未提到 ZLBENCH_API_TOKEN"
  fi
done

# 显式旁路：ZLBENCH_INSECURE_UNAUTH_BIND=1 允许启动（超时 124 表示在监听）。
# 旁路必须打印 WARN，不能静默放行。
for cmd in ui agent; do
  out=$(ZLBENCH_INSECURE_UNAUTH_BIND=1 timeout 2 "${BIN}" "${cmd}" --host 0.0.0.0 --port "$((PORT + 3))" 2>&1)
  rc=$?
  if [ "${rc}" -eq 124 ]; then
    pass "${cmd}: ZLBENCH_INSECURE_UNAUTH_BIND=1 显式旁路可启动"
  else
    fail "${cmd}: 旁路期望超时 124（在监听），实际 ${rc}: ${out}"
  fi
  if printf '%s' "${out}" | grep -q 'ZLBENCH_INSECURE_UNAUTH_BIND=1 已显式放行'; then
    pass "${cmd}: 旁路打印 WARN 告警"
  else
    fail "${cmd}: 旁路未打印 WARN 告警"
  fi
done

# 回环绑定无令牌必须能起来（否则门禁变成"全禁"，把正常本地用法也打死）
timeout 2 "${BIN}" ui --port "$((PORT + 2))" >/dev/null 2>&1
rc=$?
if [ "${rc}" -eq 124 ]; then
  pass "ui: 回环绑定无令牌可启动（超时 124 表示在监听）"
else
  fail "ui: 回环绑定应可启动，实际退出码 ${rc}"
fi

# ---------------------------------------------------------------------------
# 2-4. 起一个带令牌 + 白名单的真实控制面
# ---------------------------------------------------------------------------
say "[2/8] 令牌鉴权（缺头/错令牌 = 401）"

ZLBENCH_API_TOKEN="${TOKEN}" ZLBENCH_TARGET_ALLOWLIST="127.0.0.1" \
  "${BIN}" ui --port "${PORT}" >/tmp/zlbench_sec_gate.log 2>&1 &
SERVER_PID=$!

ready=0
for _ in $(seq 1 50); do
  if curl -fsS -o /dev/null "${BASE}/api/status" 2>/dev/null; then
    ready=1
    break
  fi
  sleep 0.1
done
if [ "${ready}" -ne 1 ]; then
  say "FATAL: 控制面未在 5s 内就绪，日志："
  cat /tmp/zlbench_sec_gate.log
  exit 1
fi

post_job() {
  # /api/v1/jobs 等写路径要求 JSON Content-Type（内容类型门禁）；
  # curl -d 默认是 x-www-form-urlencoded，会先被 415 挡住而测不到鉴权/目标面。
  curl -s -o /tmp/zlbench_sec_body -w '%{http_code}' -X POST "${BASE}/api/v1/jobs" -H "Content-Type: application/json" "$@"
}

code=$(post_job -d '{"target_url":"http://127.0.0.1:8080/","concurrency":2,"duration_s":1}')
[ "${code}" = "401" ] && pass "无 Authorization：401" || fail "无 Authorization：期望 401，实际 ${code}"

code=$(post_job -H "Authorization: Bearer wrong-${TOKEN}" -d '{"target_url":"http://127.0.0.1:8080/","concurrency":2,"duration_s":1}')
[ "${code}" = "401" ] && pass "错误令牌：401" || fail "错误令牌：期望 401，实际 ${code}"

say "[3/8] 危险目标拦截（元数据/链路本地/白名单外）"

code=$(post_job -H "Authorization: Bearer ${TOKEN}" -d '{"target_url":"http://169.254.169.254/latest/meta-data/","concurrency":2,"duration_s":1}')
[ "${code}" = "400" ] && pass "云元数据 169.254.169.254：400" || fail "云元数据：期望 400，实际 ${code}"
grep -q 'metadata' /tmp/zlbench_sec_body && pass "拒绝原因可读（metadata）" || fail "拒绝原因不可读"

code=$(post_job -H "Authorization: Bearer ${TOKEN}" -d '{"target_url":"http://[fe80::1]:80/","concurrency":2,"duration_s":1}')
[ "${code}" = "400" ] && pass "IPv6 链路本地 fe80::1：400" || fail "IPv6 链路本地：期望 400，实际 ${code}"

code=$(post_job -H "Authorization: Bearer ${TOKEN}" -d '{"target_url":"http://10.0.0.9:8080/","concurrency":2,"duration_s":1}')
[ "${code}" = "400" ] && pass "白名单外主机：400" || fail "白名单外主机：期望 400，实际 ${code}"
grep -q 'ALLOWLIST' /tmp/zlbench_sec_body && pass "拒绝原因可读（ALLOWLIST）" || fail "拒绝原因不可读"

code=$(post_job -H "Authorization: Bearer ${TOKEN}" -d '{"target_url":"ftp://10.0.0.1/","concurrency":2,"duration_s":1}')
[ "${code}" = "400" ] && pass "非压测协议 ftp：400" || fail "非压测协议：期望 400，实际 ${code}"

say "[4/8] 白名单内目标仍可提交（门禁不能把正常路径一起打死）"

code=$(post_job -H "Authorization: Bearer ${TOKEN}" -d '{"target_url":"http://127.0.0.1:8080/","concurrency":2,"duration_s":1}')
case "${code}" in
  200|201|202)
    pass "白名单内 127.0.0.1：${code}（已受理）"
    ;;
  429)
    # 429 = 已有任务在跑；只关心"没被安全层拦掉"
    pass "白名单内 127.0.0.1：429（在跑，未被安全层拒绝）"
    ;;
  *)
    fail "白名单内 127.0.0.1：期望 2xx/429，实际 ${code} body=$(cat /tmp/zlbench_sec_body)"
    ;;
esac

say "[5/8] 第二轮评审收口项（分片收齐 / 必填目标 / sha 门 / 优雅退出 / 引号单一来源）"

# 5.1 >32KB 请求体：必须 413，而不是"单次 recv 当收齐"后静默半解析
big_body=$(printf '{"target_url":"http://127.0.0.1:8080/","concurrency":2,"duration_s":1,"pad":"%s"}' "$(head -c 40000 /dev/zero | tr '\0' 'a')")
code=$(post_job -H "Authorization: Bearer ${TOKEN}" --data-binary "${big_body}")
[ "${code}" = "413" ] && pass "40KB 请求体：413（超限显式拒绝）" || fail "40KB 请求体：期望 413，实际 ${code}"

# 5.2 缺 target_url 不得回落到任何默认目标（旧默认值是硬编码内网 IP）
code=$(post_job -H "Authorization: Bearer ${TOKEN}" -d '{"concurrency":2,"duration_s":1}')
[ "${code}" = "400" ] && pass "缺 target_url：400（不再打默认目标）" || fail "缺 target_url：期望 400，实际 ${code}"
grep -q 'required' /tmp/zlbench_sec_body && pass "拒绝原因可读（required）" || fail "拒绝原因不可读：$(cat /tmp/zlbench_sec_body)"

# 5.3 version --json 必须输出可解析的 git_sha（分发一致性门的探测面）
vj=$("${BIN}" version --json 2>/dev/null)
printf '%s' "${vj}" | grep -q '"git_sha"' && pass "version --json 含 git_sha" || fail "version --json 缺 git_sha：${vj}"
printf '%s' "${vj}" | grep -q '"version"' && pass "version --json 含 version" || fail "version --json 缺 version：${vj}"

# 5.4 SIGTERM 优雅退出（旧实现零信号处理：长场景 Ctrl-C 直接掐死，报表全丢）
"${BIN}" ui --port "$((PORT + 3))" >/tmp/zlbench_sig_gate.log 2>&1 &
SIG_PID=$!
for _ in $(seq 1 50); do
  curl -fsS -o /dev/null "http://127.0.0.1:$((PORT + 3))/api/status" 2>/dev/null && break
  sleep 0.1
done
kill -TERM "${SIG_PID}" 2>/dev/null
term_ok=0
for _ in $(seq 1 30); do
  if ! kill -0 "${SIG_PID}" 2>/dev/null; then term_ok=1; break; fi
  sleep 0.1
done
wait "${SIG_PID}" 2>/dev/null
if [ "${term_ok}" -eq 1 ]; then
  pass "ui: SIGTERM 在 3s 内退出"
else
  fail "ui: SIGTERM 未收尾（仍在运行）"
  kill -9 "${SIG_PID}" 2>/dev/null || true
fi
if ss -lnt 2>/dev/null | grep -q ":$((PORT + 3)) "; then
  fail "ui: 退出后端口 $((PORT + 3)) 仍被占用"
else
  pass "ui: 退出后监听端口已释放"
fi

# 5.5 引号/转义只允许一个实现（P0-1 根因是第二条分发路径自己拼引号）
if [ -f src/orchestrator/remote_exec.zig ] &&
   grep -q 'remote_exec.zig' src/orchestrator/cluster.zig &&
   grep -q 'remote_exec.zig' src/scenarios/capacity.zig; then
  pass "cluster/capacity 均经 remote_exec 收口"
else
  fail "分发原语未收口（存在第二套引号实现）"
fi
if grep -nE '" -c \{d\} -t' src/orchestrator/cluster.zig src/scenarios/capacity.zig >/dev/null 2>&1; then
  fail "仍存在裸拼参数串（未走 Argv token）"
else
  pass "无裸拼参数串残留"
fi

# ---------------------------------------------------------------------------
# 6. 长驻部署交接：systemd 单元 + 安装器 fail-closed（评审 P2-11）
# ---------------------------------------------------------------------------
say "[6/8] systemd 单元与安装器"

UNIT_DIR="${SCRIPT_DIR}/systemd"
INSTALLER="${SCRIPT_DIR}/install_zlbench_units.sh"
if [ ! -f "${INSTALLER}" ]; then
  fail "缺安装器 scripts/install_zlbench_units.sh"
else
  pass "安装器存在"
fi

for unit in zlbench-ui zlbench-agent; do
  uf="${UNIT_DIR}/${unit}.service"
  if [ ! -f "${uf}" ]; then
    fail "缺单元 ${unit}.service"
    continue
  fi
  # 单元引用的 env 文件路径必须与安装器落盘的文件名逐字一致：
  # 不一致时 "-/etc/zlbench/xxx.env" 会静默跳过，服务带着默认值跑，改配置看起来"没生效"。
  want="EnvironmentFile=-/etc/zlbench/${unit}.env"
  if grep -qF "${want}" "${uf}"; then
    pass "${unit}: EnvironmentFile 与安装器命名一致"
  else
    fail "${unit}: EnvironmentFile 命名漂移（应为 ${want}）"
  fi
  if [ ! -f "${UNIT_DIR}/${unit}.env.example" ]; then
    fail "${unit}: 缺 ${unit}.env.example（安装器无从生成 0600 配置）"
  else
    pass "${unit}: env 模板齐备"
  fi
  # 默认值必须排在 EnvironmentFile 之前：systemd 后声明者胜出，顺序写反会覆盖掉用户配置
  line_env=$(grep -n '^Environment=' "${uf}" | head -1 | cut -d: -f1)
  line_file=$(grep -n '^EnvironmentFile=' "${uf}" | cut -d: -f1)
  if [ -n "${line_env}" ] && [ -n "${line_file}" ] && [ "${line_env}" -lt "${line_file}" ]; then
    pass "${unit}: Environment= 默认值排在 EnvironmentFile= 之前"
  else
    fail "${unit}: Environment=/EnvironmentFile= 顺序颠倒，env 文件会被默认值覆盖"
  fi
  if grep '^ExecStart=' "${uf}" | grep -qi 'token'; then
    fail "${unit}: ExecStart 里出现 token（命令行会被 ps/systemctl show 读到）"
  else
    pass "${unit}: ExecStart 不含密钥"
  fi
  if command -v systemd-analyze >/dev/null 2>&1; then
    if systemd-analyze verify "${uf}" >/dev/null 2>&1; then
      pass "${unit}: systemd-analyze verify 通过"
    else
      fail "${unit}: systemd-analyze verify 报错"
    fi
  fi
done

# 含 token 的 env 文件权限过宽必须拒绝安装（fail-closed，不是告警）
GATE_ENV_DIR="$(mktemp -d /tmp/zlbench_gate_env.XXXXXX)"
trap 'cleanup; rm -rf "${GATE_ENV_DIR}"' EXIT
install -m 0644 "${UNIT_DIR}/zlbench-agent.env.example" "${GATE_ENV_DIR}/zlbench-agent.env"
out=$(ZLBENCH_ENV_DIR="${GATE_ENV_DIR}" bash "${INSTALLER}" --component agent --dry-run --bin "${BIN}" 2>&1)
rc=$?
if [ "${rc}" -ne 0 ] && printf '%s' "${out}" | grep -q '0600'; then
  pass "安装器：env 文件 0644 时拒绝安装并提示 0600"
else
  fail "安装器：权限过宽的 env 文件未被拒绝（rc=${rc}）"
fi
out=$(bash "${INSTALLER}" --component bogus --dry-run 2>&1)
rc=$?
if [ "${rc}" -ne 0 ] && printf '%s' "${out}" | grep -q '未知\|--component'; then
  pass "安装器：非法 --component 直接失败"
else
  fail "安装器：非法 --component 未被拒绝（rc=${rc}）"
fi

# ---------------------------------------------------------------------------
# 7. 任务历史落盘可恢复 + agent 并发额度契约（评审 P2-9 / P2-10）
# ---------------------------------------------------------------------------
say "[7/8] 任务历史落盘与 agent 并发额度"

if "${BIN}" help agent 2>&1 | grep -q -- '--max-tasks'; then
  pass "agent help 暴露 --max-tasks（能力不能被藏起来）"
else
  fail "agent help 未列出 --max-tasks"
fi
if grep -q 'agent concurrency limit reached' "${REPO_ROOT}/src/agent/agent_rpc.zig"; then
  pass "超限派发返回显式 429（不排队、不假装接受）"
else
  fail "缺 429 并发闸门"
fi

JOBSTORE="${GATE_ENV_DIR}/jobs.jsonl"
JOBPORT=$((PORT + 3))
JOBBASE="http://127.0.0.1:${JOBPORT}"
ZLBENCH_JOB_STORE="${JOBSTORE}" "${BIN}" ui --port "${JOBPORT}" >/tmp/zlbench_gate_job.log 2>&1 &
JOB_PID=$!
trap 'kill "${JOB_PID}" 2>/dev/null || true; wait "${JOB_PID}" 2>/dev/null || true; cleanup; rm -rf "${GATE_ENV_DIR}"' EXIT

ready=0
for _ in $(seq 1 50); do
  if curl -fsS -o /dev/null "${JOBBASE}/api/status" 2>/dev/null; then ready=1; break; fi
  sleep 0.1
done
if [ "${ready}" -ne 1 ]; then
  fail "任务历史门禁：ui 未能在 ${JOBPORT} 启动"
else
  # 指向一个必然连不上的端口：本段只验"落盘 + 重启可恢复"，与压测是否成功无关
  jid=$(curl -s -X POST "${JOBBASE}/api/v1/jobs" -H "Content-Type: application/json" -d '{"url":"http://127.0.0.1:1/","concurrency":1,"duration":"1s"}' |
    sed -n 's/.*"job_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  if [ -n "${jid}" ]; then
    pass "异步任务受理并回 job_id（${jid}）"
  else
    fail "异步任务未回 job_id"
  fi

  wrote=0
  for _ in $(seq 1 50); do
    [ -s "${JOBSTORE}" ] && { wrote=1; break; }
    sleep 0.1
  done
  if [ "${wrote}" -eq 1 ]; then
    pass "任务状态已落盘（进程外可见，崩溃/重启不再丢历史）"
  else
    fail "任务未落盘：${JOBSTORE} 为空或不存在"
  fi

  kill "${JOB_PID}" 2>/dev/null || true
  wait "${JOB_PID}" 2>/dev/null || true
  ZLBENCH_JOB_STORE="${JOBSTORE}" "${BIN}" ui --port "${JOBPORT}" >/tmp/zlbench_gate_job2.log 2>&1 &
  JOB_PID=$!
  ready=0
  for _ in $(seq 1 50); do
    if curl -fsS -o /dev/null "${JOBBASE}/api/status" 2>/dev/null; then ready=1; break; fi
    sleep 0.1
  done
  hist=$(curl -s "${JOBBASE}/api/v1/jobs")
  if [ "${ready}" -eq 1 ] && printf '%s' "${hist}" | grep -qF "${jid}"; then
    pass "重启后历史可恢复（${jid} 仍在面板里）"
  else
    fail "重启后历史丢失"
  fi
  # 落盘是事件流（RUNNING + 终态多行），回放必须按 job_id 归并成一条
  dup=$(printf '%s' "${hist}" | grep -oF "\"${jid}\"" | wc -l)
  if [ "${dup}" -eq 1 ]; then
    pass "事件流按 job_id 归并（历史里不出现重复条目）"
  else
    fail "历史出现 ${dup} 条同 id 条目（未按 job_id 归并）"
  fi
fi

say "[8/8] webui 分层结构与依赖方向（#12 拆分的回归护栏）"

WEBUI_DIR="${REPO_ROOT}/src/webui"
# 拆分后各层文件必须存在，缺一层就说明有人把代码又堆回单文件
for layer in futex http_util jobs jobs_baseline routes routes_dispatch job_spec webui; do
  if [ -f "${WEBUI_DIR}/${layer}.zig" ]; then
    pass "分层文件存在：src/webui/${layer}.zig"
  else
    fail "分层文件缺失：src/webui/${layer}.zig（#12 拆分被回退）"
  fi
done

# 前端资源拆分：index.html 只保留结构，样式/脚本外置；回退会让单文件重新膨胀。
ASSET_DIR="${WEBUI_DIR}/assets"
for f in index.html styles.css js/app.js js/core.js js/i18n.js js/state.js js/chart.js \
  js/endpoints.js js/nodes.js js/history.js js/ci.js js/runner.js; do
  if [ -f "${ASSET_DIR}/${f}" ]; then
    pass "前端资源存在：src/webui/assets/${f}"
  else
    fail "前端资源缺失：src/webui/assets/${f}（页面拆分被回退）"
  fi
done
if [ -f "${ASSET_DIR}/index.html" ]; then
  html_bytes=$(wc -c < "${ASSET_DIR}/index.html")
  if [ "${html_bytes}" -le 40000 ]; then
    pass "index.html 保持轻量 ${html_bytes} <= 40000 字节"
  else
    fail "index.html 膨胀到 ${html_bytes} 字节（内联资源回退？）"
  fi
  if grep -q '<style' "${ASSET_DIR}/index.html"; then
    fail "index.html 重新内联了 <style> 块"
  else
    pass "index.html 未内联 <style>"
  fi
  if grep -qE '<script[^>]*>[[:space:]]*[^<[:space:]]' "${ASSET_DIR}/index.html"; then
    fail "index.html 重新内联了脚本代码"
  else
    pass "index.html 未内联脚本代码"
  fi
  if grep -q 'href="styles.css"' "${ASSET_DIR}/index.html" && grep -q 'src="js/app.js"' "${ASSET_DIR}/index.html"; then
    pass "index.html 使用相对资源路径（支持子路径/IDE 预览）"
  else
    fail "index.html 资源路径不是相对路径（子路径预览会 404）"
  fi
fi

# 单文件行数上限：webui.zig 只该是 façade，层文件不许重新长成 1.8k 行巨兽
max_lines_for() { case "$1" in webui) echo 400;; routes) echo 1100;; *) echo 900;; esac; }
for layer in futex http_util jobs jobs_baseline routes webui; do
  f="${WEBUI_DIR}/${layer}.zig"
  [ -f "${f}" ] || continue
  n=$(wc -l < "${f}")
  cap=$(max_lines_for "${layer}")
  if [ "${n}" -le "${cap}" ]; then
    pass "src/webui/${layer}.zig 行数 ${n} <= ${cap}"
  else
    fail "src/webui/${layer}.zig 膨胀到 ${n} 行（上限 ${cap}）"
  fi
done

# 关键符号必须落在它该在的层，且全仓只定义一次（防复制粘贴式拆分）
# 只数"真定义"：`const X = mod.X;` 这类跨文件别名不算定义，否则护栏会被自己误伤。
def_count() { # def_count <name> <file>
  awk -v n="${1}" '
    $0 ~ "^(pub )?(fn|const|var) " n "([ (:{=]|$)" && $0 !~ "= [A-Za-z_][A-Za-z0-9_]*\\." { c++ }
    END { print c + 0 }
  ' "${2}"
}
owns() { # owns <symbol> <expected layer>
  local total=0 where="" f c
  for f in "${WEBUI_DIR}"/*.zig; do
    c=$(def_count "${1}" "${f}")
    if [ "${c}" -gt 0 ]; then
      total=$((total + c))
      where="${where} $(basename "${f}" .zig)"
    fi
  done
  if [ "${total}" -eq 1 ] && [ "${where}" = " ${2}" ]; then
    pass "${1} 唯一定义于 ${2}.zig"
  else
    fail "${1} 定义不唯一或不在 ${2}.zig（实际:${where:- 无}，共 ${total} 处）"
  fi
}
# 位置坐标随 sanctioned 拆分更新：dispatch 归 routes_dispatch，spec 解析归 job_spec
owns startServer webui
owns handleClientThread routes_dispatch
owns parseJobSpecFromHttp job_spec
owns sendJsonResponse http_util
owns FutexMutex futex

# 依赖方向：底层不得回指上层，否则拆分只是换了个目录的循环依赖
no_upref() { # no_upref <base> <上层名...>
  local base="$1" up leak=""
  shift
  for up in "$@"; do
    grep -qF "@import(\"${up}.zig\")" "${WEBUI_DIR}/${base}.zig" && leak="${leak} ${up}"
  done
  if [ -z "${leak}" ]; then
    pass "${base}.zig 未回指上层（$*）"
  else
    fail "${base}.zig 反向依赖上层:${leak}"
  fi
}
no_upref futex jobs routes webui
no_upref http_util jobs routes webui

# @import 必须真被使用：死 import 会把整层编译图绑死，拆分收益归零
dead_import=""
for layer in futex http_util jobs jobs_baseline routes webui; do
  f="${WEBUI_DIR}/${layer}.zig"
  [ -f "${f}" ] || continue
  for name in $(grep -oE '^(pub )?const [A-Za-z_][A-Za-z0-9_]* = @import' "${f}" |
      awk '{ if ($1 == "pub") print $3; else print $2 }'); do
    grep -qE "(^|[^A-Za-z0-9_.])${name}[.(]" "${f}" || dead_import="${dead_import} ${layer}:${name}"
  done
done
if [ -z "${dead_import}" ]; then
  pass "webui 各层无死 import"
else
  fail "存在未使用的 import（编译图被无谓绑定）:${dead_import}"
fi

# 新层的 test 不会自动进测试图，必须在 main.zig 显式挂载（否则覆盖率静默塌陷）
for layer in futex http_util jobs jobs_baseline routes; do
  if grep -qF "_ = @import(\"webui/${layer}.zig\")" "${REPO_ROOT}/src/main.zig"; then
    pass "main.zig 已把 ${layer}.zig 挂进测试图"
  else
    fail "main.zig 未挂载 webui/${layer}.zig 的测试（该层单测不会运行）"
  fi
done

say "=== 结果: ${CHECKS} 项断言, ${FAILS} 项失败 ==="
if [ "${FAILS}" -ne 0 ]; then
  say "控制面安全门禁失败"
  exit 1
fi
say "控制面安全门禁通过"
exit 0
