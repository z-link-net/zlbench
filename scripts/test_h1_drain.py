#!/usr/bin/env python3
"""Real local H1 cutoff/drain check against the built zlbench binary."""
import json
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path


def run_case(binary, status, delay, timeout):
    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    listener.settimeout(3)
    port = listener.getsockname()[1]
    observed = {"requests": 0, "error": None}

    def serve():
        try:
            conn, _ = listener.accept()
            with conn:
                conn.settimeout(2)
                pending = b""
                while b"\r\n\r\n" not in pending:
                    pending += conn.recv(4096)
                observed["requests"] += pending.count(b"GET / HTTP/1.1")
                time.sleep(delay)
                if status is not None:
                    response = (f"HTTP/1.1 {status} {'OK' if status == 200 else 'Error'}\r\n"
                                "Content-Length: 2\r\nConnection: keep-alive\r\n\r\nok").encode()
                    conn.sendall(response)
                conn.settimeout(0.7)
                try:
                    while True:
                        more = conn.recv(4096)
                        if not more:
                            break
                        observed["requests"] += more.count(b"GET / HTTP/1.1")
                except socket.timeout:
                    pass
        except Exception as exc:  # surfaced in main thread
            observed["error"] = exc
        finally:
            listener.close()

    thread = threading.Thread(target=serve)
    thread.start()
    result = subprocess.run(
        [str(binary), "run", "-p", "h1", "-c", "1", "-t", "1", "-d", "200ms",
         "--warmup", "0", "--timeout", timeout, "--json", f"http://127.0.0.1:{port}/"],
        capture_output=True, text=True, timeout=8,
    )
    thread.join(timeout=3)
    assert not thread.is_alive(), "fixture server did not stop"
    assert observed["error"] is None, observed["error"]
    report = json.loads(result.stdout[result.stdout.index("{"):])
    assert observed["requests"] == 1, observed
    assert report["requests_sent"] == 1, report
    assert report["requests_inflight"] == 0, report
    assert report["requests_completed"] == 0, report
    assert report["qps"] == 0, report
    assert report["drain_duration_s"] > 0, report
    assert report["drain_duration_s"] < 0.8, report
    return result.returncode, report


def main():
    binary = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1] / "zig-out/bin/zlbench"
    code, report = run_case(binary, 200, 0.35, "1s")
    assert code == 2 and report["requests_drained_completed"] == 1, (code, report)
    assert report["requests_drained_non_2xx"] == 0 and report["requests_aborted_at_stop"] == 0, report
    code, report = run_case(binary, 500, 0.35, "1s")
    assert code == 2 and report["requests_drained_completed"] == 1, (code, report)
    assert report["requests_drained_non_2xx"] == 1 and report["validity_reason"] == "non_2xx_response", report
    code, report = run_case(binary, None, 0.5, "300ms")
    assert code == 2 and report["requests_drained_completed"] == 0, (code, report)
    assert report["requests_drained_failed"] + report["requests_aborted_at_stop"] == 1, report
    print("H1_DRAIN_RESULT=PASS")


if __name__ == "__main__":
    main()
