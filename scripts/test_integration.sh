#!/usr/bin/env bash
# zlbench 端到端集成测试门禁（fail-closed）
#
# 覆盖：
#   H1  —— 由 scripts/test_cli_gate.py 覆盖（本脚本不重复）
#   H2  —— 真实 nginx(ssl+http2) 互操作：GET + 大 body POST（DATA 分帧/流控回归）
#   H3  —— 真实 aioquic HTTP/3 服务器互操作：GET + 并发流 + 大 body POST（跨包回归）
#
# 依赖缺失时对应用例 SKIP（不判定失败），存在但断言失败则 FAIL（exit 1）。
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT/zig-out/bin/zlbench"
[ -x "$BIN" ] || { echo "FATAL: $BIN not found (run 'zig build -Doptimize=ReleaseFast' first)"; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAILED=0
PASS=0
SKIP=0

cert="$TMP/cert.pem"
key="$TMP/key.pem"
openssl req -x509 -newkey rsa:2048 -keyout "$key" -out "$cert" -days 1 -nodes \
    -subj "/CN=localhost" -addext "subjectAltName=IP:127.0.0.1,DNS:localhost" >/dev/null 2>&1 || {
    echo "FATAL: openssl cert generation failed"; exit 1;
}

# 运行 zlbench 并断言功能互操作正确：
#   - completed > 0（请求确实走通）
#   - status_2xx == completed（响应可解析且为 2xx，验证分帧/流控/QPACK 正确）
#   - 错误率 < 1%（容忍真实服务端对 keep-alive/HTTP2 连接的周期性回收）
# 使用 --tolerate-errors 放宽 fail-closed 门禁（严格的 zero-error 门禁由
# scripts/test_cli_gate.py 在受控夹具上覆盖）；互操作正确性由下方断言保证。
run_bench() {
    local url="$1"; shift
    local json rc
    json="$("$BIN" --json --tolerate-errors -c 4 -t 2 -d 3s --timeout 2s "$@" "$url" 2>/dev/null)"
    rc=$?
    if [ $rc -eq 1 ] || [ -z "$json" ]; then
        echo "  FAIL: zlbench failed (rc=$rc) ($url $*)"; return 1
    fi
    JSON="$json" URL="$url" ARGS="$*" python3 -c '
import json, os, sys
m = json.loads(os.environ["JSON"])
sent = m["requests_sent"]
completed = m["requests_completed"]
errs = m["requests_failed"] + m["errors_connect"] + m["errors_timeout"] + m["errors_read_write"]
ok = completed > 0 and m["status_2xx"] == completed and errs <= max(1, sent // 100)
if not ok:
    sys.stderr.write("FAIL interop {} {} sent={} completed={} status_2xx={} errs={} valid={}\n".format(os.environ["URL"], os.environ["ARGS"], sent, completed, m["status_2xx"], errs, m["valid"]))
    sys.exit(1)
'
    return $?
}

wait_port() {
    local port="$1" pid="$2" tries=0
    while [ $tries -lt 50 ]; do
        if (echo >/dev/tcp/127.0.0.1/"$port") 2>/dev/null; then return 0; fi
        if ! kill -0 "$pid" 2>/dev/null; then return 1; fi
        sleep 0.1; tries=$((tries + 1))
    done
    return 1
}

# QUIC 为 UDP：就绪探测改为等待服务器日志就绪行
wait_h3_ready() {
    local logfile="$1" pid="$2" tries=0
    while [ $tries -lt 60 ]; do
        if grep -q "H3 server ready" "$logfile" 2>/dev/null; then return 0; fi
        if ! kill -0 "$pid" 2>/dev/null; then return 1; fi
        sleep 0.1; tries=$((tries + 1))
    done
    return 1
}

# ============================================================================
# H2：nginx (ssl + http2)
# ============================================================================
h2_case() {
    echo "[H2] nginx ssl+http2 interop"
    if ! command -v nginx >/dev/null 2>&1; then
        echo "  SKIP: nginx not installed"; SKIP=$((SKIP + 1)); return 0
    fi
    if ! nginx -V 2>&1 | grep -q http_v2_module; then
        echo "  SKIP: nginx lacks http_v2_module"; SKIP=$((SKIP + 1)); return 0
    fi

    local conf="$TMP/nginx.conf" root="$TMP/www" port=18443
    mkdir -p "$root"
    echo "ok" >"$root/index.html"
    cat >"$conf" <<EOF
pid $TMP/nginx.pid;
error_log $TMP/nginx_error.log;
worker_processes 1;
events { worker_connections 256; }
http {
    access_log off;
    # 默认 keepalive_requests=1000 会周期性收割 keep-alive 连接并丢掉在途请求，
    # 造成与客户端无关的 ~0.1% 失败；压测场景下放开以保持基准纯净。
    keepalive_requests 1000000;
    keepalive_timeout 120s;
    server {
        listen 127.0.0.1:$port ssl http2;
        ssl_certificate $cert;
        ssl_certificate_key $key;
        server_name 127.0.0.1;
        root $root;
        location / { default_type text/plain; return 200 "ok"; }
    }
}
EOF
    nginx -c "$conf" >/dev/null 2>&1
    local ok=0
    sleep 0.3
    if [ -f "$TMP/nginx.pid" ] && wait_port "$port" "$(cat "$TMP/nginx.pid")"; then
        if run_bench "https://127.0.0.1:$port/" --h2; then
            # 大 body POST：验证 DATA 分帧 + 发送侧流控（regression P0-6）
            local body
            body="$(head -c 4096 /dev/zero | tr '\0' 'x')"
            if run_bench "https://127.0.0.1:$port/" --h2 -X POST --data "$body"; then
                echo "  PASS: H2 GET + POST(4KB body)"
                ok=1; PASS=$((PASS + 1))
            else
                FAILED=$((FAILED + 1))
            fi
        else
            FAILED=$((FAILED + 1))
        fi
    else
        echo "  FAIL: nginx failed to start"
        FAILED=$((FAILED + 1))
    fi
    if [ -f "$TMP/nginx.pid" ]; then
        kill "$(cat "$TMP/nginx.pid")" 2>/dev/null
        sleep 0.2
    fi
    return 0
}

# ============================================================================
# H3：aioquic HTTP/3 服务器
# ============================================================================
h3_case() {
    echo "[H3] aioquic HTTP/3 interop"
    if ! python3 -c "import aioquic" >/dev/null 2>&1; then
        echo "  SKIP: python aioquic not installed"; SKIP=$((SKIP + 1)); return 0
    fi

    local port=18444
    python3 "$ROOT/tools/aioquic_h3_server.py" --cert "$cert" --key "$key" --port "$port" >"$TMP/h3.log" 2>&1 &
    local h3pid=$!
    if ! wait_h3_ready "$TMP/h3.log" "$h3pid"; then
        echo "  FAIL: aioquic H3 server failed to start"; cat "$TMP/h3.log"
        FAILED=$((FAILED + 1)); return 0
    fi

    local ok=0
    if run_bench "https://127.0.0.1:$port/" --h3 -c 2 -t 1; then
        # 并发流：多流多路复用
        if run_bench "https://127.0.0.1:$port/" --h3 -c 2 -t 1 -s 4; then
            # 大 body POST：跨 QUIC 包发送（regression P0-5）
            local body
            body="$(head -c 6000 /dev/zero | tr '\0' 'y')"
            if run_bench "https://127.0.0.1:$port/" --h3 -c 2 -t 1 -X POST --data "$body"; then
                echo "  PASS: H3 GET + streams(4) + POST(6KB body)"
                ok=1; PASS=$((PASS + 1))
            fi
        fi
    fi
    if [ "$ok" -eq 0 ]; then
        FAILED=$((FAILED + 1))
    fi
    kill "$h3pid" 2>/dev/null
    return 0
}

h2_case
h3_case

echo "=============================================================="
echo "integration: PASS=$PASS FAIL=$FAILED SKIP=$SKIP"
echo "TEST_INTEGRATION_RESULT=$([ $FAILED -eq 0 ] && echo PASS || echo FAIL)"
[ $FAILED -eq 0 ]
