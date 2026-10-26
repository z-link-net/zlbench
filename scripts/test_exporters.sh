#!/usr/bin/env bash
# 导出器解析门禁 —— fail-closed。
#
# 目标：证明 --csv / --junit / --prom 产出的字节能被"真实解析器"吃下。
# zlbench 的 CSV/JUnit/Prometheus 导出面向 Jenkins/GitLab/Prometheus，
# 一旦自由文本字段（含逗号的 URL、含 & 的 query）未转义，会直接让下游解析失败。
# 单测里的子串断言只能证明"转义发生了"，证明不了"产物合法"——这里用真解析器补上。
#
# 用法：bash scripts/test_exporters.sh [binary]
#   默认 binary = ./zig-out/bin/zlbench
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BIN="${1:-${REPO_ROOT}/zig-out/bin/zlbench}"
PORT="${ZLBENCH_EXP_TEST_PORT:-18127}"
CHECKS=0
FAILS=0
FIX_PID=""

pass() { CHECKS=$((CHECKS + 1)); printf '  [PASS] %s\n' "$*"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf '  [FAIL] %s\n' "$*"; }
# run_check <描述> <命令...>：命令退出 0 记 PASS，否则记 FAIL（只记一次）
run_check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; "$@" 2>&1 | sed 's/^/       /'; fi; }

cleanup() {
  if [ -n "${FIX_PID}" ] && kill -0 "${FIX_PID}" 2>/dev/null; then
    kill -TERM "${FIX_PID}" 2>/dev/null || true
    wait "${FIX_PID}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

if [ ! -x "${BIN}" ]; then
  fail "binary not found: ${BIN} (先跑 zig build)"
  printf 'EXPORTER_GATE_RESULT=FAIL checks=%d fails=%d\n' "${CHECKS}" "${FAILS}"
  exit 1
fi

WORK="$(mktemp -d)"
CSV="${WORK}/r.csv"; XML="${WORK}/r.xml"; PROM="${WORK}/r.prom"

# HTTP/1.1 keep-alive 夹具（不能用 http.server：它每响应关链会制造传输错误）
python3 - "${PORT}" <<'PYEOF' &
import socket, threading, sys, time
port = int(sys.argv[1])
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", port)); srv.listen(256)
srv.settimeout(1.0)
stop = time.time() + 40
body = b"hello"
resp = b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: keep-alive\r\n\r\n" % len(body) + body
def handle(c):
    try:
        c.settimeout(5.0)
        buf = b""
        while True:
            try: d = c.recv(65536)
            except Exception: break
            if not d: break
            buf += d
            while b"\r\n\r\n" in buf:
                head, _, buf2 = buf.partition(b"\r\n\r\n")
                c.sendall(resp); buf = buf2
    except Exception:
        pass
    finally:
        try: c.close()
        except Exception: pass
while time.time() < stop:
    try: c, _ = srv.accept()
    except socket.timeout: continue
    threading.Thread(target=handle, args=(c,), daemon=True).start()
PYEOF
FIX_PID=$!
sleep 1

# 含逗号、& 和双引号的敌意 URL（三字符分别打穿 CSV/XML/Prometheus 的转义面）
HOSTILE_URL="http://127.0.0.1:${PORT}/a?x=1,2&y=\"q\""
curl -s -o /dev/null "http://127.0.0.1:${PORT}/a?x=1,2" || fail "fixture not reachable at ${PORT}"

"${BIN}" run --h1 -c 4 -t 1 -d 2s --tolerate-errors --json \
  --csv "${CSV}" --junit "${XML}" --prom "${PROM}" \
  "${HOSTILE_URL}" >"${WORK}/run.log" 2>&1 || true

[ -s "${CSV}" ] && pass "csv produced" || fail "csv missing/empty"
[ -s "${XML}" ] && pass "junit produced" || fail "junit missing/empty"
[ -s "${PROM}" ] && pass "prom produced" || fail "prom missing/empty"

cat > "${WORK}/check_csv.py" <<'PYEOF'
import csv, sys
rows = list(csv.reader(open(sys.argv[1], newline='')))
assert len(rows) >= 2, "need header+row"
ncols = len(rows[0])
assert ncols == 30, f"header has {ncols} cols, want 30"
for i, r in enumerate(rows):
    assert len(r) == ncols, f"row {i} has {len(r)} cols, header {ncols} (列错位)"
assert any(any('x=1,2' in f for f in r) for r in rows), "hostile url split/lost"
PYEOF

cat > "${WORK}/check_xml.py" <<'PYEOF'
import xml.etree.ElementTree as ET, sys
root = ET.parse(sys.argv[1]).getroot()   # 裸 & 或未转义 < 会在此抛 ParseError
assert root.tag == "testsuite", root.tag
tc = root.find("testcase"); assert tc is not None
name = tc.get("name", "")
assert 'x=1,2&y="q"' in name, f"url not round-tripped: {name!r}"
PYEOF

cat > "${WORK}/check_prom.py" <<'PYEOF'
import re, sys
metric_line = re.compile(r'^[a-zA-Z_:][a-zA-Z0-9_:]*(\{.*\})?[ ]+[-+0-9eE_.NaInf]+$')
raw = open(sys.argv[1]).read()
assert '\\"q\\"' in raw, 'target label double-quote not escaped'
for ln in raw.splitlines():
    if not ln.strip() or ln.startswith('#'): continue
    assert metric_line.match(ln), f"bad exposition line: {ln!r}"
PYEOF

run_check "csv: real parser, 30 cols conserved, url intact" python3 "${WORK}/check_csv.py" "${CSV}"
run_check "junit: well-formed XML, url round-trips through real parser" python3 "${WORK}/check_xml.py" "${XML}"
run_check "prom: exposition grammar holds, url quote escaped" python3 "${WORK}/check_prom.py" "${PROM}"

printf 'EXPORTER_GATE_RESULT=%s checks=%d fails=%d\n' \
  "$([ "${FAILS}" -eq 0 ] && echo PASS || echo FAIL)" "${CHECKS}" "${FAILS}"
[ "${FAILS}" -eq 0 ] || exit 1
