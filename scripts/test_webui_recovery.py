import hashlib
import json
import os
import socket
import subprocess
import threading
import time
from collections import Counter
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from sys import argv
from urllib.error import HTTPError
from urllib.request import Request, urlopen

binary = str(Path(argv[1]).resolve())
out = Path(argv[2]).resolve()
out.mkdir(parents=True, exist_ok=True)
cfg = out / "zlbench.toml"
store = out / "jobs.jsonl"
token = "replay-fixture"
env = {**os.environ, "ZLBENCH_API_TOKEN": token, "ZLBENCH_JOB_STORE": str(store),
       "ZLBENCH_TARGET_ALLOWLIST": "127.0.0.1"}
hits = Counter()
steady_ports = set()
slow_next = threading.Event()
slow_seen = threading.Event()


def port(host):
    with socket.socket() as sock:
        sock.bind((host, 0))
        return sock.getsockname()[1]


def api(base, path, body=None, auth=True):
    headers = {"Content-Type": "application/json"}
    if auth:
        headers["Authorization"] = "Bearer " + token
    req = Request(base + path, data=None if body is None else json.dumps(body).encode(), headers=headers)
    try:
        with urlopen(req, timeout=8) as response:
            return response.status, json.load(response)
    except HTTPError as error:
        payload = error.read()
        return error.code, json.loads(payload) if payload.startswith(b"{") else payload.decode()


def wait(probe, seconds=18, startup=False):
    until = time.monotonic() + seconds
    while time.monotonic() < until:
        try:
            result = probe()
        except OSError:
            if not startup:
                raise
        else:
            if result:
                return result
        time.sleep(.1)
    raise AssertionError("Timed out: " + probe.__name__)


@contextmanager
def service(args, base, path, log_name, overrides=None):
    with (out / log_name).open("wb") as log, subprocess.Popen(
        [binary, *args], env={**env, **(overrides or {})}, stdout=log, stderr=log
    ) as process:
        try:
            wait(lambda: api(base, path)[0] == 200, startup=True)
            yield
        finally:
            process.terminate()
            try:
                process.wait(timeout=6)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


class Target(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        hits[self.client_address[0]] += 1
        if self.path == "/steady":
            steady_ports.add(self.client_address[1])
        if self.path == "/interval-failure" and slow_next.is_set():
            slow_next.clear()
            slow_seen.set()
            time.sleep(1.7)
        time.sleep(.015)
        try:
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"ok")
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *_):
        pass


agent_ip, vip = "127.0.0.2", "127.0.0.3"
agent_port, control_port = port(agent_ip), port("127.0.0.1")
control_url = f"http://127.0.0.1:{control_port}"
ensure_mode = f'[cluster]\nagent_mode = true\nagent_port = {agent_port}\n'
preset = ('[soak]\nduration_s = 3.4\nconcurrency = 9\ninterval_s = 1.0\n'
          '[sla]\nmax_p99_ms = 333.0\nmin_qps = 3\nmax_error_rate = 2.5\n')
cfg.write_text(ensure_mode + f'[[cluster.generators]]\nip = "{agent_ip}"\nvips = ["{vip}"]\n' + preset)
legacy = {"host": "historic", "bind_ip": "192.0.2.1", "conns": 1, "success": True,
          "qps": 2, "p99_ms": 1, "requests_sent": 1, "requests_completed": 1, "requests_failed": 0,
          "requests_aborted_at_stop": 0, "status_2xx": 1, "errors_connect": 0,
          "errors_timeout": 0, "errors_read_write": 0, "error_msg": None}
store.write_text(json.dumps({"job_id": "job-1000", "status": "COMPLETED", "endpoint_json": json.dumps([legacy])}) + "\n")
ui_args = ["ui", "--host", "127.0.0.1", "--port", str(control_port), "-C", str(cfg)]


def list_jobs():
    code, jobs = api(control_url, "/api/v1/jobs")
    assert code == 200, jobs
    return {job["job_id"]: job for job in jobs}


def export(path):
    request = Request(control_url + path, headers={"Authorization": "Bearer " + token})
    with urlopen(request, timeout=8) as response:
        return response.read().decode()


def finish(path):
    code, result = api(control_url, path)
    assert code == 200, result
    return result if result["status"] != "RUNNING" else None


with ThreadingHTTPServer(("127.0.0.1", 0), Target) as peer:
    thread = threading.Thread(target=peer.serve_forever, daemon=True)
    thread.start()
    try:
        with service(["agent", "--host", agent_ip, "--port", str(agent_port), "--max-tasks", "2"],
                     f"http://{agent_ip}:{agent_port}", "/agent/v1/health", "agent.log"):
            with service(ui_args, control_url, "/api/status", "ui-original.log"):
                code, presets = api(control_url, "/api/scenarios")
                assert code == 200 and presets["soak"] == {"duration_s": 3.4, "concurrency": 9, "min_qps": 3,
                                                           "max_p99_ms": 333, "max_error_rate": 2.5}, presets
                code, legacy_conf = api(control_url, "/api/v1/jobs/job-1000/rerun", {})
                assert code == 409 and list_jobs()["job-1000"]["run_config"] is None, legacy_conf
                assert list_jobs()["job-1000"]["legacy_endpoint_ids"] == ["endpoint:historic@192.0.2.1"]
                assert api(control_url, "/api/v1/jobs/rerun", {})[0] == 404
                spec = {"project": "replay", "target_url": f"http://127.0.0.1:{peer.server_port}/",
                        "scenario": "soak", "protocol": "h1", "dns_resolver": "posix", "verify_tls": True,
                        "prefer_ipv6": True, "distributed": True, "nodes": [agent_ip], "concurrency": 2,
                        "duration_s": 1.6, "max_p99_ms": 888.5, "min_qps": 0.0, "max_error_rate": 5.5,
                        "warmup_s": 0, "streams": 3, "rate_limit": 45, "cpu_offset": 1, "thread_count": 1,
                        "sut_id": "fixture-backend-a"}
                # H1 cleartext lets the node selection test preserve the TLS flag without generating certificates.
                code, original = api(control_url, "/api/v1/jobs", spec)
                assert code == 201, original
                before = wait(lambda: finish(original["poll_url"]))
                assert before["sample_valid"] and before["sla_pass"], before
                original_config = list_jobs()[original["job_id"]]["run_config"]
                expected = {**spec, "nodes": [f"endpoint:{agent_ip}@{agent_ip}", f"endpoint:{agent_ip}@{vip}"]}
                assert {k: original_config["spec"][k] for k in expected} == expected, original_config
                assert original_config["agent_port"] == agent_port and original_config["transport"] == "agent"
                digest = hashlib.sha256(Path(binary).read_bytes()).hexdigest()
                assert original_config["controller_sha256"] == digest
                code, legacy_evidence = api(control_url, "/api/v1/jobs/job-1000/evidence")
                assert code == 200 and legacy_evidence["evidence"]["report"] is None
                code, saved_evidence = api(control_url, original["poll_url"] + "/evidence")
                assert code == 200
                report = saved_evidence["evidence"]["report"]
                nodes = saved_evidence["nodes"]
                assert report["target_rate_qps"] == 90 and report["requests_sent"] > 0, saved_evidence
                assert all(node["target_rate_qps"] == 45 and node["generator"]["binary_sha256"] == digest
                           and node["worker_cpu_ids"] for node in nodes), nodes
                formats = ("/summary.md", "/report.html", "/metrics")
                saved_exports = {suffix: export(original["poll_url"] + suffix) for suffix in formats}
                assert all(digest in saved_exports[suffix] for suffix in formats[:2]), saved_exports.keys()
                pin_path = original["poll_url"] + "/pin"
                assert api(control_url, pin_path, {}, auth=False)[0] == 401
                assert api(control_url, "/api/v1/jobs/pin", {})[0] == 404
                assert api(control_url, "/api/v1/jobs/job-1000/pin", {})[0] == 409
                assert api(control_url, pin_path, {}) == (200, {"pinned": True})
                assert api(control_url, pin_path, {}) == (200, {"pinned": True})
                assert list_jobs()[original["job_id"]]["baseline_pinned"] is True
                for invalid in ({"streams": 0}, {"warmup_s": -1}, {"cpu_offset": 1.5},
                                {"scenario": "blast", "global_rate_limit": 90}):
                    assert api(control_url, "/api/v1/jobs", {**spec, **invalid})[0] == 400
                assert set(hits) == {agent_ip, vip}, hits
                if "--soak-report" in argv:
                    code, distributed = api(control_url, original["poll_url"] + "/soak")
                    assert code == 200 and distributed["settings"]["interval_s"] == 1, distributed
                    assert {node["source"] for node in distributed["endpoints"]} == {agent_ip, vip}, distributed
                    assert distributed["trend"] and any(point["rss_kb"] and point["fds"] for point in distributed["trend"]), distributed
                    assert distributed["verdict"] == before["soak_verdict"] == "PASS" and not distributed["incomplete"], distributed
                    assert distributed["cluster_intervals"] >= 1 and distributed["cluster_first_failure"] is None, distributed
                    assert all(node["full_trend"] for node in distributed["endpoints"]), distributed
                    agent_url = f"http://{agent_ip}:{agent_port}"
                    code, agent_result = api(agent_url, "/agent/v1/task/status")
                    assert code == 200 and len(agent_result["tasks"]) >= 2, agent_result
                    for task in agent_result["tasks"][-2:]:
                        path = f'/agent/v1/task/status?task={task["task_id"]}&sample_cursor='
                        _, page_result = api(agent_url, path + "0")
                        page = page_result["sample_page"]
                        rows = [row for row in page["items"] if "t_s" in row]
                        assert len(rows) >= 2 and rows[-1]["t_s"] >= 1.55, rows
                        _, caught_up = api(agent_url, path + str(page["next_cursor"]))
                        assert caught_up["sample_page"] == {"next_cursor": page["next_cursor"], "more": False, "items": []}
                    (out / "soak-distributed.json").write_text(json.dumps(distributed, indent=2) + "\n")

            with service(ui_args, control_url, "/api/status", "ui-restarted.log"):
                assert list_jobs()[original["job_id"]]["run_config"] == original_config
                assert api(control_url, original["poll_url"] + "/evidence") == (200, saved_evidence)
                assert all(export(original["poll_url"] + suffix) == saved_exports[suffix] for suffix in formats)
                if "--soak-report" in argv:
                    assert api(control_url, original["poll_url"] + "/soak") == (200, distributed)
                path = original["poll_url"] + "/rerun"
                assert api(control_url, path, {}, auth=False)[0] == 401
                code, replay = api(control_url, path, {"target_url": "ignored"})
                assert code == 201 and replay["job_id"] != original["job_id"], replay
                after = wait(lambda: finish(replay["poll_url"]))
                assert after["sample_valid"] and after["sla_pass"], after
                assert list_jobs()[replay["job_id"]]["run_config"] == original_config
                assert set(hits) == {agent_ip, vip}, hits
                (out / "rerun.json").write_text(json.dumps({"before": before, "after": after, "config": original_config,
                                                         "source_requests": dict(hits)}, indent=2) + "\n")
                code, paced = api(control_url, "/api/v1/jobs", {
                    **spec, "scenario": "blast", "duration_s": 2, "rate_limit": None, "global_rate_limit": 91,
                })
                assert code == 201, paced
                assert wait(lambda: finish(paced["poll_url"]))["sample_valid"]
                code, paced_evidence = api(control_url, paced["poll_url"] + "/evidence")
                assert code == 200
                assert [node["target_rate_qps"] for node in paced_evidence["nodes"]] == [46, 45], paced_evidence
                (out / "paced-evidence.json").write_text(json.dumps(paced_evidence, indent=2) + "\n")


            cfg.write_text(ensure_mode + f'[[cluster.generators]]\nip = "{agent_ip}"\n' + preset)
            with service(ui_args, control_url, "/api/status", "ui-drift.log"):
                total = hits.total()
                code, changed = api(control_url, original["poll_url"] + "/rerun", {})
                assert code == 409 and "endpoints have changed" in changed["message"], changed
                assert hits.total() == total and len(list_jobs()) == 4
                (out / "topology-drift.json").write_text(json.dumps(changed, indent=2) + "\n")
                if "--steady-smoke" in argv:
                    code, sustained = api(control_url, "/api/v1/jobs", {
                        **spec, "target_url": f"http://127.0.0.1:{peer.server_port}/steady",
                        "distributed": False, "nodes": [], "concurrency": 1, "duration_s": 45,
                    })
                    assert code == 201, sustained
                    begin = time.monotonic()
                    result = wait(lambda: finish(sustained["poll_url"]), seconds=60)
                    seconds = time.monotonic() - begin
                    assert result["sample_valid"] and result["sla_pass"], result
                    assert result["metrics"]["total_requests"] > 100 and seconds >= 44 and len(steady_ports) == 1
                    (out / "steady.json").write_text(json.dumps({
                        "result": result, "observed_seconds": seconds, "tcp_connections": len(steady_ports),
                    }, indent=2) + "\n")
                if "--soak-report" in argv:
                    code, sustained = api(control_url, "/api/v1/jobs", {
                        **spec, "target_url": f"http://127.0.0.1:{peer.server_port}/interval-failure",
                        "distributed": False, "nodes": [], "concurrency": 1, "duration_s": 6, "min_qps": 8,
                    })
                    assert code == 201, sustained
                    wait(lambda: api(control_url, "/api/status")[1].get("phase") == "measuring")
                    slow_next.set()
                    assert slow_seen.wait(3)
                    result = wait(lambda: finish(sustained["poll_url"]))
                    assert result["sample_valid"] and not result["sla_pass"] and result["metrics"]["qps"] >= 8, result
                    code, report = api(control_url, sustained["poll_url"] + "/soak")
                    assert code == 200 and report["endpoints"][0]["first_failure"]["reason"] == "interval_qps", report
                    assert report["endpoints"][0]["peak_rss_kb"] and report["endpoints"][0]["peak_fds"], report
                    assert len(report["trend"]) >= 3, report
                    (out / "soak-interval-failure.json").write_text(json.dumps({
                        "result": result, "report": report,
                    }, indent=2) + "\n")
                    code, missing = api(control_url, "/api/v1/jobs", {
                        **spec, "distributed": False, "nodes": [], "concurrency": 1, "duration_s": .1,
                    })
                    assert code == 201
                    result = wait(lambda: finish(missing["poll_url"]))
                    assert result["overall_sla_pass"] is True and result["sample_valid"], result
                    assert result["soak_verdict"] == "INCOMPLETE" and not result["sla_pass"], result
                    _, report = api(control_url, missing["poll_url"] + "/soak")
                    assert report["verdict"] == "INCOMPLETE"
                    for extension in ("/summary.md", "/report.html"):
                        body = export(missing["poll_url"] + extension)
                        assert "SLA INCOMPLETE" in body and "Whole-run SLA" in body and "Sample coverage: Incomplete" in body
                        body = export(sustained["poll_url"] + extension)
                        assert "first breach: interval_qps" in body and "Long-run verdict" in body
                    (out / "soak-incomplete.json").write_text(json.dumps(result, indent=2) + "\n")
        # Remove the normal history from the service's view while preserving the fixture.
        store.replace(out / "jobs-before-archive-only.jsonl")
        with service(ui_args, control_url, "/api/status", "ui-archive-only.log"):
            rows = list_jobs()
            archived = rows[original["job_id"]]
            assert len(rows) == 1 and archived["archived_only"] and archived["baseline_pinned"], rows
            assert api(control_url, original["poll_url"] + "/evidence") == (200, saved_evidence)
            assert all(export(original["poll_url"] + suffix) == saved_exports[suffix] for suffix in formats)
            code, new_job = api(control_url, "/api/v1/jobs", {
                **spec, "scenario": "blast", "distributed": False, "nodes": [], "duration_s": .5,
            })
            assert code == 201 and new_job["job_id"] != original["job_id"], new_job
            wait(lambda: finish(new_job["poll_url"]))
            assert api(control_url, original["poll_url"] + "/unpin", {}) == (200, {"pinned": False})
            assert api(control_url, original["poll_url"] + "/evidence")[0] == 404
            assert original["job_id"] not in list_jobs()
            (out / "archive-only.json").write_text(json.dumps(archived, indent=2) + "\n")
        # Restore the regular history for optional soak recovery scenarios.
        (out / "jobs-before-archive-only.jsonl").replace(store)
        agent_url = f"http://{agent_ip}:{agent_port}"
        if "--soak-report" in argv:
            with service(["agent", "--host", agent_ip, "--port", str(agent_port)], agent_url,
                         "/agent/v1/health", "agent-budget.log",
                         {"ZLBENCH_AGENT_SAMPLE_MAX_BYTES": "128", "ZLBENCH_AGENT_SAMPLE_TTL_SECONDS": "2"}):
                with service(ui_args, control_url, "/api/status", "ui-budget.log"):
                    code, accepted = api(control_url, "/api/v1/jobs", {
                        **spec, "nodes": [agent_ip], "concurrency": 1, "duration_s": 2.1,
                    })
                    assert code == 201, accepted
                    final = wait(lambda: finish(accepted["poll_url"]))
                    assert final["overall_sla_pass"] and final["soak_verdict"] == "INCOMPLETE", final
                    _, report = api(control_url, accepted["poll_url"] + "/soak")
                    assert report["endpoints"][0]["sample_loss"] == "budget_exceeded", report
                    status_path = "/agent/v1/task/status?sample_cursor=0"
                    _, status = api(agent_url, status_path)
                    assert status["sample_loss"] == "budget_exceeded", status
                    page = status["sample_page"]
                    assert page["next_cursor"] <= 128 and {"sample_loss": "budget_exceeded"} in page["items"], page
                    def expired():
                        _, status = api(agent_url, status_path)
                        return status["sample_loss"] == "retention_expired" and status["sample_page"] is None
                    wait(expired, seconds=5)
                    (out / "soak-budget.json").write_text(json.dumps({"result": final, "report": report, "page": page}, indent=2) + "\n")
    finally:
        peer.shutdown()
        thread.join()
print("WEBUI_REPLAY_RESULT=PASS")
