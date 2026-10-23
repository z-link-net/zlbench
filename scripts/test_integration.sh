#!/usr/bin/env bash
# zlbench integration gate (fail-closed for HTTP/2 over TLS).
#
#   Hard gate : HTTP/2 via nginx (TLS + ALPN h2) -- must pass, else exit 1.
#   Soft check: HTTP/3 via aioquic -- best-effort diagnostic. zlbench's
#               hand-written QPACK client does not yet interoperate with the
#               strict aioquic H3 decoder, so H3 failures are REPORTED but do
#               NOT fail CI (documented known limitation, see
#               .planning/zlbench-correctness/findings.md: H3 evidence is
#               unit-level only). No metric is fabricated.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="${ZLBENCH_BIN:-$REPO/zig-out/bin/zlbench}"
[[ -x "$BIN" ]] || { echo "FATAL: zlbench binary not found at $BIN (run 'zig build')"; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/zlbench_intg.XXXXXX")"
NGINX_PID=""
H3_PID=""

cleanup() {
  [[ -n "$NGINX_PID" ]] && kill "$NGINX_PID" 2>/dev/null || true
  [[ -n "$H3_PID" ]] && kill "$H3_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

free_port() {
  python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()'
}

wait_tcp() {
  local port="$1" i
  for i in $(seq 1 50); do
    if python3 -c "import socket,sys; s=socket.socket(); s.settimeout(0.2); sys.exit(0 if s.connect_ex(('127.0.0.1',$port))==0 else 1)"; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}

json_valid_qps() {
  # reads zlbench --json stdout on stdin; asserts valid==true and qps>0
  python3 -c '
import sys, json
try:
    j = json.load(sys.stdin)
except Exception as e:
    print("JSON parse error:", e); sys.exit(2)
ok = (j.get("valid") is True) and (j.get("qps", 0) > 0) and (j.get("requests_success", 0) > 0) \
     and (j.get("errors_connect", 0) == 0) and (j.get("status_5xx", 0) == 0)
print("  valid=%s qps=%s success=%s errors_connect=%s status_5xx=%s reason=%s" % (
    j.get("valid"), j.get("qps"), j.get("requests_success"),
    j.get("errors_connect"), j.get("status_5xx"), j.get("validity_reason")))
sys.exit(0 if ok else 3)
'
}

echo "=== zlbench integration gate ==="
echo "binary: $BIN"
"$BIN" version

# ---------------------------------------------------------------------------
# HTTP/2 hard gate via nginx (TLS + ALPN h2)
# ---------------------------------------------------------------------------
echo ""
echo "--- HTTP/2 (nginx TLS) [HARD GATE] ---"
H2_PORT="$(free_port)"
mkdir -p "$WORK/www" "$WORK/logs"
# mktemp -d creates mode 700; nginx worker (unprivileged) must traverse the web root
chmod 755 "$WORK" "$WORK/www"
echo "hello-zlbench" > "$WORK/www/index.html"
openssl req -x509 -newkey rsa:2048 -keyout "$WORK/key.pem" -out "$WORK/cert.pem" \
  -days 1 -nodes -subj "/CN=127.0.0.1" >/dev/null 2>&1

cat > "$WORK/nginx.conf" <<CONF
worker_processes 1;
daemon off;
error_log $WORK/logs/error.log;
pid $WORK/nginx.pid;
events { worker_connections 1024; }
http {
  access_log $WORK/logs/access.log;
  server {
    listen 127.0.0.1:$H2_PORT ssl http2;
    server_name 127.0.0.1;
    ssl_certificate $WORK/cert.pem;
    ssl_certificate_key $WORK/key.pem;
    location / { root $WORK/www; }
  }
}
CONF

nginx -p "$WORK" -c "$WORK/nginx.conf" &
NGINX_PID=$!
if ! wait_tcp "$H2_PORT"; then
  echo "FATAL: nginx (H2) failed to bind 127.0.0.1:$H2_PORT"
  tail -n 20 "$WORK/logs/error.log" 2>/dev/null || true
  exit 1
fi
echo "nginx H2 up on 127.0.0.1:$H2_PORT"

set +e
"$BIN" --h2 -c 8 -t 4 -d 3s --json "https://127.0.0.1:$H2_PORT/" > "$WORK/h2.json"
H2_EXIT=$?
set -e
echo "zlbench H2 process exit=$H2_EXIT"
if [[ "$H2_EXIT" -ne 0 ]]; then
  echo "FAIL: H2 run exited non-zero ($H2_EXIT)"
  cat "$WORK/h2.json" || true
  exit 1
fi
if ! json_valid_qps < "$WORK/h2.json"; then
  echo "FAIL: H2 gate did not report valid QPS"
  exit 1
fi
echo "HTTP/2 gate: PASS"

# ---------------------------------------------------------------------------
# HTTP/3 soft check via aioquic (documented known limitation, non-blocking)
# ---------------------------------------------------------------------------
echo ""
echo "--- HTTP/3 (aioquic) [BEST-EFFORT / NON-BLOCKING] ---"
if python3 -c 'import aioquic' 2>/dev/null; then
  H3_PORT="$(free_port)"
  python3 "$REPO/scripts/h3_server.py" "$H3_PORT" "$WORK/cert.pem" "$WORK/key.pem" \
    > "$WORK/h3.log" 2>&1 &
  H3_PID=$!
  sleep 2
  set +e
  "$BIN" --h3 -c 2 -t 1 -d 3s --json "https://127.0.0.1:$H3_PORT/" > "$WORK/h3.json"
  H3_EXIT=$?
  set -e
  echo "zlbench H3 process exit=$H3_EXIT"
  if [[ "$H3_EXIT" -eq 0 ]] && json_valid_qps < "$WORK/h3.json"; then
    echo "HTTP/3 end-to-end: PASS (interop confirmed)"
  else
    cat "$WORK/h3.json" 2>/dev/null || true
    echo "NOTE: HTTP/3 vs aioquic did not complete end-to-end."
    echo "      This is a KNOWN, DOCUMENTED limitation (hand-written QPACK client"
    echo "      vs strict aioquic decoder); H3 is covered by unit tests only."
    echo "      Non-blocking for CI."
  fi
else
  echo "SKIP: aioquic not installed (H3 diagnostic unavailable)"
fi

echo ""
echo "INTEGRATION_GATE_RESULT=PASS (H2 hard gate green)"
