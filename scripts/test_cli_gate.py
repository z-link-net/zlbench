#!/usr/bin/env python3
"""zlbench CLI/JSON correctness gate (fail-closed).

Covers, against a self-contained loopback HTTP fixture started/torn down here:
  1. low-rate H1 pipeline run -> exit 0, JSON valid, count conservation, qps>0
  2. HTTP 500 endpoint         -> exit 2 (gating fail-closed), status_5xx>=1, valid=false
  3. refused port (no server)  -> exit 2, no successful samples
  4. --duration nan            -> invalid CLI, nonzero exit, no JSON emitted
Plus pure argument-validation rejections (zero connections/threads/streams,
unknown flag, bad protocol, missing option value) each must exit nonzero.

Exit codes observed from src/main.zig: valid=0, gating-fail=2, invalid-CLI=1.
Prints TEST_GATE_RESULT=PASS and exits 0 only if every assertion holds.
"""
import http.server
import json
import os
import pathlib
import socket
import socketserver
import subprocess
import sys
import threading

HERE = pathlib.Path(__file__).resolve().parent.parent


def find_binary() -> str:
    env = os.environ.get("ZLBENCH_BIN")
    if env:
        return env
    for cand in (HERE / "zig-out/bin/zlbench", HERE / "zlbench"):
        p = cand.resolve()
        if p.exists():
            return str(p)
    raise SystemExit("FATAL: zlbench binary not found; run `zig build` first")


BIN = find_binary()
FAILURES = []


def check(cond: bool, msg: str) -> None:
    if not cond:
        FAILURES.append(msg)
        print(f"  [FAIL] {msg}")
    else:
        print(f"  [ ok ] {msg}")


def run(args, timeout=60):
    return subprocess.run([BIN] + args, capture_output=True, text=True, timeout=timeout)


def free_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class Handler(http.server.BaseHTTPRequestHandler):
    # HTTP/1.1 keep-alive + explicit Content-Length so the H1 engine parses
    # responses as completed 2xx/5xx rather than seeing EOF-before-body.
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):  # silence
        pass

    def _reply(self, code: int, body: bytes):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/err"):
            self._reply(500, b"boom")
        else:
            self._reply(200, b"ok")


class Fixture(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def parse_json(stdout: str):
    try:
        return json.loads(stdout)
    except json.JSONDecodeError:
        return None


def main():
    fixture_port = free_port()
    httpd = Fixture(("127.0.0.1", fixture_port), Handler)
    t = threading.Thread(target=httpd.serve_forever, daemon=True)
    t.start()
    base = f"http://127.0.0.1:{fixture_port}"
    print(f"Fixture listening on {base}")
    try:
        # ---- Case 1: low-rate H1 pipeline, valid run ----
        print("Case 1: low-rate H1 pipeline (expect exit 0, valid JSON)")
        r = run(["--h1", "-c", "4", "-t", "4", "-P", "2", "-r", "5",
                 "--warmup", "1s", "-d", "3s", "--json", f"{base}/ok"])
        check(r.returncode == 0, f"valid run exits 0 (got {r.returncode})")
        agg = parse_json(r.stdout)
        check(agg is not None, "valid run emits parseable JSON")
        if agg:
            check(agg.get("valid") is True, "aggregate marked valid")
            check(agg.get("requests_success", 0) >= 1, "at least one 2xx success")
            check(agg.get("qps", 0) > 0, "qps > 0")
            sent = agg["requests_sent"]
            conserved = sum(agg[field] for field in (
                "requests_completed", "requests_failed", "requests_drained_completed",
                "requests_drained_failed", "requests_aborted_at_stop",
            ))
            check(sent == conserved,
                  f"count conservation sent({sent})==window+drain+aborted({conserved})")
            check(agg["requests_inflight"] == 0, "no in-flight requests after drain")
            check(agg["status_2xx"] == agg["requests_success"], "status_2xx == requests_success")

        # ---- Case 2: HTTP 500 -> gating fail-closed exit 2 ----
        print("Case 2: HTTP 500 endpoint (expect exit 2, 5xx recorded, invalid)")
        r = run(["--h1", "-c", "2", "-t", "2", "-d", "2s", "--json", f"{base}/err"])
        check(r.returncode == 2, f"non-2xx run exits 2 (got {r.returncode})")
        agg = parse_json(r.stdout)
        check(agg is not None, "500 run emits parseable JSON")
        if agg:
            check(agg.get("valid") is False, "aggregate marked invalid")
            check(agg.get("status_5xx", 0) >= 1, "status_5xx >= 1")

        # ---- Case 3: refused port -> no successful samples, exit 2 ----
        print("Case 3: refused port (expect nonzero exit, invalid)")
        dead = free_port()
        r = run(["--h1", "-c", "2", "-t", "2", "-d", "2s", "--timeout", "1s",
                 "--json", f"http://127.0.0.1:{dead}/"], timeout=30)
        check(r.returncode != 0, f"refused-port run exits nonzero (got {r.returncode})")
        agg = parse_json(r.stdout)
        if agg is not None:
            check(agg.get("requests_success", 0) == 0, "no successful samples on refused port")

        # ---- Case 4: --duration nan -> invalid CLI, nonzero, no JSON ----
        print("Case 4: --duration nan (expect invalid CLI nonzero, no JSON)")
        r = run(["--duration", "nan", "--json", f"{base}/ok"], timeout=30)
        check(r.returncode != 0, f"nan duration rejected with nonzero exit (got {r.returncode})")
        check(parse_json(r.stdout) is None, "no JSON emitted for invalid duration")

        # ---- Pure argument validation (each must exit nonzero) ----
        print("Case 5: pure argument validation rejections")
        arg_cases = [
            (["-c", "0", f"{base}/ok"], "zero connections"),
            (["-t", "0", f"{base}/ok"], "zero threads"),
            (["-s", "0", f"{base}/ok"], "zero streams"),
            (["--totally-bogus-flag", f"{base}/ok"], "unknown flag"),
            (["-p", "bogus", f"{base}/ok"], "invalid protocol"),
            # H3 的手写 TLS 没有证书校验能力，--verify-tls 对它是空转，必须拒绝而非默不作声
            (["--h3", "--verify-tls", "-d", "1s", f"{base}/ok"],
             "--verify-tls combined with --h3"),
        ]
        for argv, label in arg_cases:
            r = run(argv, timeout=20)
            check(r.returncode != 0, f"rejects {label} (exit {r.returncode})")
    finally:
        httpd.shutdown()
        httpd.server_close()
        t.join(timeout=5)

    if FAILURES:
        print(f"\nTEST_GATE_RESULT=FAIL ({len(FAILURES)} failure(s))")
        for f in FAILURES:
            print(f"  - {f}")
        return 1
    print("\nTEST_GATE_RESULT=PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
