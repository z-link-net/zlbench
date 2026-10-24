#!/usr/bin/env bash
# test_h1_keepalive_close.sh
# HTTP/1.1 闭环对服务端 `Connection: close` 的处理回归（ZB-6 判据实验）。
#
# 缺陷形态：响应解析若不读 Connection 头，客户端会把下一个请求写进服务端已宣告必关的连接，
# 该请求 100% 拿不到响应；又因读侧 EOF 分支不记 errors_read_write，报表只表现为
# 「requests_failed 尾数 + valid=False」，看着像被压侧掉包。
#
# 判据（可证伪）：固定负载，只改 nginx keepalive_requests 把服务端收链频率放大，
# 若 requests_failed ≈ 成功数 / keepalive_requests（转化率≈1）即为该竞态；修复后应恒为 0。
# 本脚本把 keepalive_requests 压到很小（默认 40），使几千请求的短跑就产生数百次收链，
# 从而把「偶发竞态」变成「确定性断言」。
#
# 用法：./scripts/test_h1_keepalive_close.sh [kr1 kr2 ...]   # 默认跑 1000 200 40 4 四档
# 依赖：nginx（临时前缀目录起停，不碰系统配置）、zig 构建产物 zlbench。
# 退出码：0=全部档位通过；1=有档位失败或缺依赖（fail-closed，绝不静默跳过）。
set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="${ZLB_BIN:-$REPO/zig-out/bin/zlbench}"
KRS=("${@:-}")
[[ -n "${KRS[0]:-}" ]] || KRS=(1000 200 40 4)

command -v nginx >/dev/null 2>&1 || { echo "H1_CLOSE_RESULT=FAIL (缺 nginx)"; exit 1; }
[[ -x "$BIN" ]] || { echo "H1_CLOSE_RESULT=FAIL (缺 $BIN，先 zig build)"; exit 1; }

W="$(mktemp -d /tmp/h1krw.XXXXXX)"
mkdir -p "$W/www"; chmod 755 "$W"
printf 'x' > "$W/www/index.html"
PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')"

# nginx 必须用 TERM 停：kill -9 master 会让 worker 变 ppid=1 存活并继续持有旧 listening socket，
# 累积起来会把后续测得的 qps 打到几十，看着像代码回归（已踩过）。
stop_nginx() {
    if [[ -f "$W/n.pid" ]]; then
        kill "$(cat "$W/n.pid")" 2>/dev/null || true
        for _ in $(seq 1 40); do [[ -e "$W/n.pid" ]] || break; sleep 0.1; done
    fi
    pkill -f "nginx: (master|worker)" 2>/dev/null || true
    sleep 0.2
}
trap 'stop_nginx; rm -rf "$W"' EXIT

start_nginx() { # $1 = keepalive_requests
    stop_nginx
    cat > "$W/n.conf" <<CONF
worker_processes 2;
daemon off;
error_log $W/e.log warn;
pid $W/n.pid;
events { worker_connections 4096; }
http {
  access_log off;
  keepalive_requests $1;
  server { listen 127.0.0.1:$PORT; location / { root $W/www; } }
}
CONF
    nginx -p "$W" -c "$W/n.conf" >"$W/o.log" 2>&1 &
    for _ in $(seq 1 80); do
        python3 -c "import socket,sys;s=socket.socket();s.settimeout(0.2);sys.exit(0 if s.connect_ex(('127.0.0.1',$PORT))==0 else 1)" && return 0
        sleep 0.1
    done
    echo "nginx 未能起监听 (keepalive_requests=$1)"; return 1
}

overall=0
echo "=== H1 服务端收链回归（bin=$BIN）==="
for kr in "${KRS[@]}"; do
    start_nginx "$kr" || { overall=1; break; }
    "$BIN" --h1 -c 16 -t 4 -d 5s --json "http://127.0.0.1:$PORT/" > "$W/r.json" 2>/dev/null
    python3 - "$W/r.json" "$kr" <<'PY'
import json, sys
j = json.load(open(sys.argv[1]))
kr = int(sys.argv[2])
ok, fail = j['requests_success'], j['requests_failed']
closes = ok / kr
verdict = 'PASS' if (fail == 0 and j['valid'] and ok > 0) else 'FAIL'
print("  keepalive_requests=%-5s 成功=%-8s 预计收链≈%-6.0f requests_failed=%-4s "
      "errors_read_write=%-3s valid=%-5s %s"
      % (kr, ok, closes, fail, j['errors_read_write'], j['valid'], verdict))
if verdict == 'FAIL':
    print("         旧缺陷特征：failed ≈ 收链次数（转化率 %.3f），reason=%s"
          % ((fail / closes) if closes else float('nan'), j.get('validity_reason')))
sys.exit(0 if verdict == 'PASS' else 1)
PY
    [[ $? -eq 0 ]] || overall=1
    stop_nginx
done

if [[ $overall -eq 0 ]]; then
    echo "H1_CLOSE_RESULT=PASS (各 keepalive_requests 档位均 0 失败且 valid=true)"
else
    echo "H1_CLOSE_RESULT=FAIL"
fi
exit $overall
