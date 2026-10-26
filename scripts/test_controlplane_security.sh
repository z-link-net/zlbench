#!/usr/bin/env bash
# 控制面安全门禁（b5f/b5g）——fail-closed，任一断言不成立即退出 1。
#
# 覆盖四类风险，全部是"静默放行会造成真实事故"的那种：
#   1. 绑定面：非回环绑定 + 无令牌 = 拒绝启动（退出码 2），不是只告警。
#   2. 鉴权面：配了令牌后，缺头/错令牌一律 401。
#   3. 目标面：云元数据/链路本地地址永远 400；白名单外主机 400 且回传原因。
#   4. 环境面：白名单生效时，登记的 host:port 仍可正常提交（不能把门禁做成全禁）。
#
# 用法：bash scripts/test_controlplane_security.sh [binary]
#   默认 binary = ./zig-out/bin/zlbench
set -uo pipefail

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
# 1. 绑定面：非回环 + 无令牌必须拒绝启动
# ---------------------------------------------------------------------------
say "[1/4] 非回环绑定在无令牌时拒绝启动"

for cmd in ui agent; do
  out=$("${BIN}" "${cmd}" --host 0.0.0.0 --port "$((PORT + 1))" 2>&1)
  rc=$?
  if [ "${rc}" -eq 2 ]; then
    pass "${cmd}: 退出码 2（fail-closed）"
  else
    fail "${cmd}: 期望退出码 2，实际 ${rc}"
  fi
  if printf '%s' "${out}" | grep -q 'ZLBENCH_API_TOKEN'; then
    pass "${cmd}: 拒绝原因提到 ZLBENCH_API_TOKEN"
  else
    fail "${cmd}: 拒绝原因未提示补偿动作"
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
say "[2/4] 令牌鉴权（缺头/错令牌 = 401）"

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
  curl -s -o /tmp/zlbench_sec_body -w '%{http_code}' -X POST "${BASE}/api/v1/jobs" "$@"
}

code=$(post_job -d '{"target_url":"http://127.0.0.1:8080/","concurrency":2,"duration_s":1}')
[ "${code}" = "401" ] && pass "无 Authorization：401" || fail "无 Authorization：期望 401，实际 ${code}"

code=$(post_job -H "Authorization: Bearer wrong-${TOKEN}" -d '{"target_url":"http://127.0.0.1:8080/","concurrency":2,"duration_s":1}')
[ "${code}" = "401" ] && pass "错误令牌：401" || fail "错误令牌：期望 401，实际 ${code}"

say "[3/4] 危险目标拦截（元数据/链路本地/白名单外）"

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

say "[4/4] 白名单内目标仍可提交（门禁不能把正常路径一起打死）"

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

say "=== 结果: ${CHECKS} 项断言, ${FAILS} 项失败 ==="
if [ "${FAILS}" -ne 0 ]; then
  say "控制面安全门禁失败"
  exit 1
fi
say "控制面安全门禁通过"
exit 0
