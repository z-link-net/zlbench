#!/usr/bin/env bash
# zlbench HTTP/3 客户端 ↔ aioquic HTTP/3 服务端（第三方实现）互操作冒烟。
#
#   验证目标: 手写 QPACK（静态表）编码的请求 HEADERS 能否被严格第三方解码器解出，
#             以及响应方向能否被我们的客户端正确消费。
#   非门禁:   单次冒烟、固定响应形态、本机回环、不做证书校验。能力面（动态表/
#             trailers/push/DATAGRAM）不在此脚本的主张范围内。
#   依赖:     python3 + aioquic（含 pylsqpack）、openssl。缺失即 fail-closed 退出。
#
# 用法:  scripts/h3_interop_smoke.sh          # 需先 zig build
#        BIN=/path/to/zlbench scripts/h3_interop_smoke.sh
set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="${BIN:-$REPO/zig-out/bin/zlbench}"
SRV="$REPO/scripts/h3_aioquic_server.py"
FAIL=0

fail() { echo "  [FAIL] $*"; FAIL=$((FAIL + 1)); }
ok()   { echo "  [ ok ] $*"; }

[[ -x "$BIN" ]] || { echo "H3_INTEROP_RESULT=FAIL (binary missing: $BIN)"; exit 1; }
if ! python3 -c "import aioquic, pylsqpack" 2>/dev/null; then
  echo "H3_INTEROP_RESULT=FAIL (依赖缺失：pip install aioquic)"
  exit 1
fi
command -v openssl >/dev/null || { echo "H3_INTEROP_RESULT=FAIL (缺 openssl)"; exit 1; }

W=$(mktemp -d /tmp/h3interop.XXXXXX)
chmod 755 "$W"
openssl req -x509 -newkey rsa:2048 -keyout "$W/k.pem" -out "$W/c.pem" -days 1 -nodes -subj "/CN=127.0.0.1" >/dev/null 2>&1
P=$(python3 -c 'import socket;s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')

python3 "$SRV" --port "$P" --cert "$W/c.pem" --key "$W/k.pem" --seconds 90 > "$W/srv.log" 2>&1 &
SP=$!
trap 'kill -9 $SP 2>/dev/null; rm -rf "$W"' EXIT
for _ in $(seq 1 100); do grep -q "AIOQUIC_H3_READY" "$W/srv.log" && break; sleep 0.2; done
if ! grep -q "AIOQUIC_H3_READY" "$W/srv.log"; then
  echo "H3_INTEROP_RESULT=FAIL (aioquic 服务端未就绪)"
  sed -n '1,20p' "$W/srv.log"
  exit 1
fi
echo "=== zlbench H3 互操作冒烟 ==="
echo "服务端: aioquic ($(python3 -c "import aioquic;print(getattr(aioquic,'__version__','?'))")) 127.0.0.1:$P"
echo "客户端: $BIN"

check_shape() { # $1=标签 $2=其余 zlbench 参数...
  local label="$1"; shift
  "$BIN" --h3 "$@" -d 3s --json "https://127.0.0.1:$P/" > "$W/r.json" 2>/dev/null
  local rc=$?
  python3 - "$W/r.json" "$label" "$rc" <<'PY'
import json, sys
label, rc = sys.argv[2], sys.argv[3]
try:
    j = json.load(open(sys.argv[1]))
except Exception as e:
    print("  [FAIL] %s: 无 JSON 输出 (%s, rc=%s)" % (label, e, rc)); sys.exit(1)
bad = []
if int(rc) != 0: bad.append("exit=%s" % rc)
if j.get('status_2xx', 0) <= 0: bad.append("status_2xx=%s" % j.get('status_2xx'))
if j.get('requests_failed', 0) != 0: bad.append("requests_failed=%s" % j.get('requests_failed'))
if j.get('errors_timeout', 0) != 0: bad.append("errors_timeout=%s" % j.get('errors_timeout'))
if not j.get('valid'): bad.append("valid=%s(%s)" % (j.get('valid'), j.get('validity_reason')))
print("  [%s] %s: qps=%.1f 2xx=%s failed=%s timeout=%s valid=%s%s"
      % (" ok " if not bad else "FAIL", label, j.get('qps', 0), j.get('status_2xx'),
         j.get('requests_failed'), j.get('errors_timeout'), j.get('valid'),
         ("  <- " + ", ".join(bad)) if bad else ""))
sys.exit(1 if bad else 0)
PY
}

check_shape "单连接×10流" -c 1 -t 1 -s 10 || FAIL=$((FAIL + 1))
check_shape "4连接×8流"  -c 4 -t 2 -s 8  || FAIL=$((FAIL + 1))

# 服务端侧证据：aioquic 必须真的解码出我们的伪头，且全程无异常
if grep -q "DECODED_REQUEST" "$W/srv.log" && grep -q "':method', 'GET'" "$W/srv.log"; then
  ok "对端解码出请求 HEADERS：$(grep -m1 'DECODED_REQUEST' "$W/srv.log" | sed 's/DECODED_REQUEST //')"
else
  fail "对端未解码出任何请求 HEADERS（QPACK 静态表编码不被接受？）"
fi
if grep -qE "Traceback|Exception" "$W/srv.log"; then
  fail "对端出现协议/解码异常"
  grep -E "Error|Exception" "$W/srv.log" | head -3
else
  ok "对端全程无异常（共解码 $(grep -c 'DECODED_REQUEST' "$W/srv.log") 条采样请求头，含每 1000 条一次打点）"
fi

echo ""
if [[ $FAIL -gt 0 ]]; then
  echo "H3_INTEROP_RESULT=FAIL ($FAIL 项不通过；H3 仍为实验性，不入硬门禁)"
  exit 1
fi
echo "H3_INTEROP_RESULT=PASS (与 aioquic/pylsqpack 在 HEADERS 静态表编码方向互通成立；能力面主张仅限本脚本范围)"
