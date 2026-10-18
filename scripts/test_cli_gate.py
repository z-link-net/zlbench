#!/usr/bin/env python3
"""Run local, deterministic CLI checks for zlbench request accounting."""

from __future__ import annotations

import json
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


class FixtureHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self) -> None:
        status = 500 if self.path == "/bad" else 200
        body = b"fixture response\n"
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, _format: str, *_args: object) -> None:
        pass


class QuietThreadingHTTPServer(ThreadingHTTPServer):
    def handle_error(self, _request: object, _client_address: object) -> None:
        # Client close at the measurement deadline can interrupt a keep-alive read.
        pass


def run_case(binary: Path, url: str, args: list[str], expected_exit: int) -> dict:
    result = subprocess.run(
        [str(binary), url, "--h1", *args, "--json"],
        capture_output=True,
        text=True,
        timeout=18,
        check=False,
    )
    if result.returncode != expected_exit:
        raise AssertionError(
            f"{url}: exit {result.returncode}, expected {expected_exit}; "
            f"stdout={result.stdout!r}, stderr={result.stderr!r}"
        )
    try:
        metrics = json.loads(result.stdout)
    except json.JSONDecodeError as exc:
        raise AssertionError(f"{url}: invalid JSON: {exc}: {result.stdout!r}") from exc

    for key in (
        "requests_sent",
        "requests_completed",
        "requests_success",
        "requests_failed",
        "requests_aborted_at_stop",
        "requests_inflight",
        "latency_samples",
        "failed_latency_samples",
        "valid",
        "validity_reason",
    ):
        if key not in metrics:
            raise AssertionError(f"{url}: missing JSON field {key}")
    integer_fields = (
        "requests_sent",
        "requests_completed",
        "requests_success",
        "requests_failed",
        "requests_aborted_at_stop",
        "requests_inflight",
        "latency_samples",
        "failed_latency_samples",
        "status_2xx",
        "status_3xx",
        "status_4xx",
        "status_5xx",
        "status_other",
        "errors_connect",
        "errors_timeout",
        "errors_read_write",
    )
    if any(type(metrics[key]) is not int for key in integer_fields):
        raise AssertionError(f"{url}: count fields must be JSON integers: {metrics}")
    if type(metrics["valid"]) is not bool or type(metrics["validity_reason"]) is not str:
        raise AssertionError(f"{url}: validity fields have invalid JSON types: {metrics}")
    if not isinstance(metrics["latency_ms"], dict) or not isinstance(metrics["qps"], (int, float)):
        raise AssertionError(f"{url}: latency/qps fields have invalid JSON types: {metrics}")
    sent = metrics["requests_sent"]
    completed = metrics["requests_completed"]
    failed = metrics["requests_failed"]
    aborted = metrics["requests_aborted_at_stop"]
    inflight = metrics["requests_inflight"]
    if sent != completed + failed + aborted + inflight:
        raise AssertionError(f"{url}: request count does not conserve: {metrics}")
    status_total = sum(metrics[f"status_{bucket}"] for bucket in ("2xx", "3xx", "4xx", "5xx", "other"))
    if status_total != completed or metrics["requests_success"] != metrics["status_2xx"]:
        raise AssertionError(f"{url}: response status/success counts do not conserve: {metrics}")
    return metrics


def main() -> int:
    repo = Path(__file__).resolve().parents[1]
    binary = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else repo / "zig-out/bin/zlbench"
    if not binary.is_file():
        raise SystemExit(f"missing zlbench binary: {binary} (run `zig build` first)")

    server = QuietThreadingHTTPServer(("127.0.0.1", 0), FixtureHandler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base_url = f"http://127.0.0.1:{server.server_address[1]}"
    try:
        # Regression for slow aggregate rate with more workers and a partially
        # filled pipeline: it must drain responses and finish near the 5s window.
        low_rate = run_case(
            binary,
            base_url + "/",
            ["-t", "8", "-c", "8", "-P", "4", "-r", "1", "--warmup", "2s", "-d", "5s"],
            0,
        )
        if not low_rate["valid"] or not 4 <= low_rate["requests_sent"] <= 6:
            raise AssertionError(f"low-rate pipeline case did not produce ~5 valid samples: {low_rate}")
        if low_rate["requests_completed"] != low_rate["requests_sent"]:
            raise AssertionError(f"low-rate pipeline left requests unresolved: {low_rate}")

        non_2xx = run_case(
            binary,
            base_url + "/bad",
            ["-t", "2", "-c", "2", "-P", "1", "-r", "5", "--warmup", "200ms", "-d", "1s"],
            2,
        )
        if non_2xx["valid"] or non_2xx["validity_reason"] != "no_successful_2xx_response":
            raise AssertionError(f"500 responses must fail the validity gate: {non_2xx}")
        if non_2xx["requests_completed"] == 0 or non_2xx["requests_failed"] != 0:
            raise AssertionError(f"HTTP 500 must be a completed response: {non_2xx}")
        if non_2xx["status_5xx"] != non_2xx["requests_completed"]:
            raise AssertionError(f"HTTP 500 status count mismatch: {non_2xx}")

        # Bind then close to get a deterministic local refused port.
        refused = QuietThreadingHTTPServer(("127.0.0.1", 0), FixtureHandler)
        refused_port = refused.server_address[1]
        refused.server_close()
        zero = run_case(
            binary,
            f"http://127.0.0.1:{refused_port}/",
            ["-t", "1", "-c", "1", "-r", "5", "--warmup", "100ms", "-d", "500ms"],
            2,
        )
        if zero["valid"] or zero["validity_reason"] != "zero_requests_sent":
            raise AssertionError(f"zero-sample run must fail closed: {zero}")

        nonfinite = subprocess.run(
            [str(binary), base_url + "/", "--h1", "-d", "nan", "--json"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        if nonfinite.returncode == 0 or nonfinite.stdout.strip():
            raise AssertionError(
                "nonfinite duration must fail before benchmark/JSON output; "
                f"exit={nonfinite.returncode}, stdout={nonfinite.stdout!r}, stderr={nonfinite.stderr!r}"
            )

        print(json.dumps({"low_rate_pipeline": low_rate, "non_2xx": non_2xx, "zero_sample": zero, "nonfinite_duration_exit": nonfinite.returncode}))
        print("TEST_GATE_RESULT=PASS")
        print("process_exit_code=0")
        return 0
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=2)


if __name__ == "__main__":
    raise SystemExit(main())
