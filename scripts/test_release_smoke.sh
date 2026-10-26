#!/usr/bin/env bash
# Release 冒烟门禁（评审 P3-16）——fail-closed。
#
# 为什么需要它：仓里有大量 @intCast/@truncate，Debug（safe）构建下越界会 panic 兜底，
# 而 ReleaseFast 下越界是**静默错误值**。只跑 Debug 测试等于从没验证过优化构建的产物，
# 而发布/压测机上跑恰恰是 ReleaseFast 那个二进制。
#
# 本脚本做三件事：
#   1. 用 -Doptimize=ReleaseFast 构建到**独立 prefix**（绝不覆盖 zig-out 的 Debug 产物，
#      否则后续 CLI/安全/集成门禁会以为自己在测 safe 构建，实际测的是优化构建）；
#   2. 冒烟：version / version --json 必须落在 stdout 且是合法 JSON（sha 门的教训）；
#   3. 把既有 CLI/JSON 门禁整套对着 ReleaseFast 二进制再跑一遍（计数守恒、QPS、退出码）。
#
# 用法：bash scripts/test_release_smoke.sh          # 自行构建 ReleaseFast
#       ZLBENCH_RELEASE_BIN=/path/to/zlbench bash scripts/test_release_smoke.sh  # 只冒烟不构建
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}" || exit 1

CHECKS=0
FAILS=0
PREFIX="${ZLBENCH_RELEASE_PREFIX:-/tmp/zlbench-release-smoke-$$}"

say() { printf '%s\n' "$*"; }
pass() { CHECKS=$((CHECKS + 1)); printf '  [PASS] %s\n' "$*"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf '  [FAIL] %s\n' "$*"; }

if [ -n "${ZLBENCH_RELEASE_BIN:-}" ]; then
  BIN="${ZLBENCH_RELEASE_BIN}"
  say "[1/4] 复用已有 Release 二进制：${BIN}"
else
  say "[1/4] 构建 ReleaseFast 到独立 prefix：${PREFIX}"
  if ! zig build -Doptimize=ReleaseFast --prefix "${PREFIX}"; then
    fail "ReleaseFast 构建失败"
    say "=== 结果: ${CHECKS} 项断言, ${FAILS} 项失败 ==="
    exit 1
  fi
  BIN="${PREFIX}/bin/zlbench"
fi

if [ -x "${BIN}" ]; then
  pass "Release 二进制存在且可执行"
else
  fail "Release 二进制缺失或不可执行：${BIN}"
  say "=== 结果: ${CHECKS} 项断言, ${FAILS} 项失败 ==="
  exit 1
fi

say "[2/4] 构建模式自检（防止「以为在测 Release，其实在测 Debug」）"
# ReleaseFast 关掉了安全检查，符号表与体积都与 Debug 明显不同；
# 这里用「是否含 Debug 断言符号」做提示，用与 zig-out/Debug 的体积差做硬判据（同一份产物说明构建参数没生效）。
# 单看符号不可靠：ReleaseSafe 也带 panic 符号，所以只作信息输出，不作断言。
if command -v readelf >/dev/null 2>&1; then
  if readelf --wide --syms "${BIN}" 2>/dev/null | grep -q 'panic_'; then
    say "      注：检出 panic_ 符号（ReleaseSafe/Debug 也会有），继续用体积与运行结果判定"
  fi
  dbg_bin="${REPO_ROOT}/zig-out/bin/zlbench"
  if [ -f "${dbg_bin}" ]; then
    r_sz=$(stat -c %s "${BIN}"); d_sz=$(stat -c %s "${dbg_bin}")
    if [ "${r_sz}" -ne "${d_sz}" ]; then
      pass "Release(${r_sz}B) 与 zig-out/Debug(${d_sz}B) 不是同一个产物"
    else
      fail "Release 与 Debug 体积完全一致——很可能构建参数没生效或被相互覆盖"
    fi
  else
    say "      （zig-out 里没有 Debug 产物，跳过对照）"
  fi
else
  say "      readelf 不可用，跳过符号自检"
fi

say "[3/4] version / version --json 冒烟（stdout 口径 + JSON 可解析）"
ver_out="$("${BIN}" version 2>/dev/null)"
ver_err="$("${BIN}" version 2>&1 >/dev/null)"
if printf '%s' "${ver_out}" | grep -q 'zlbench v'; then
  pass "version 文本走 stdout"
else
  fail "version 未输出到 stdout（分布式 sha 门依赖它，走 stderr 会让远端判据永远取不到版本）"
fi
if [ -z "${ver_err//[[:space:]]/}" ]; then
  pass "version 不往 stderr 灌正文"
else
  fail "version 往 stderr 输出了正文：$(printf '%s' "${ver_err}" | head -1)"
fi

json_out="$("${BIN}" version --json 2>/dev/null)"
if printf '%s' "${json_out}" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d.get("version"); print("      version=%s sha=%s" % (d.get("version"), d.get("git_sha")))' ; then
  pass "version --json 是 stdout 上的合法 JSON"
else
  fail "version --json 无法解析（sha 门会静默失败）"
fi

say "[4/4] 对着 Release 二进制复跑 CLI/JSON 门禁（计数守恒/QPS/退出码）"
if ZLBENCH_BIN="${BIN}" python3 scripts/test_cli_gate.py >/tmp/zlbench_release_cli.log 2>&1; then
  pass "CLI/JSON 门禁在 Release 构建下同样全绿"
else
  fail "CLI/JSON 门禁在 Release 构建下失败（详见 /tmp/zlbench_release_cli.log 末尾）"
  tail -20 /tmp/zlbench_release_cli.log
fi

say "=== 结果: ${CHECKS} 项断言, ${FAILS} 项失败 ==="
if [ "${FAILS}" -ne 0 ]; then
  say "Release 冒烟门禁失败"
  exit 1
fi
say "Release 冒烟门禁通过"
[ -n "${ZLBENCH_RELEASE_PREFIX_KEEP:-}" ] || rm -rf "${PREFIX}"
exit 0
