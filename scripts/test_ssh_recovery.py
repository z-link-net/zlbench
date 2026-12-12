"""Exercise WebUI telemetry over an isolated loopback OpenSSH daemon."""
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import pwd
import socket
import subprocess
import sys
import tempfile
import threading
import time
from urllib.request import Request, urlopen
from urllib.error import HTTPError

binary = str(Path(sys.argv[1]).resolve())
output = Path(sys.argv[2]).resolve()
output.mkdir(parents=True, exist_ok=True)
client = pwd.getpwnam("nobody")
identity = {"user": client.pw_uid, "group": client.pw_gid, "extra_groups": []}
soak_report = "--soak" in sys.argv[3:]
recover_clock = "--recover-clock" in sys.argv[3:]
clock_fault = next((argument for argument in sys.argv[3:] if not argument.startswith("--")), None)


class Peer(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        with self.server.hit_lock:
            self.server.hits += 1
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"ok")

    def log_message(self, *_):
        pass


@contextmanager
def process(cmd, log_name, **kwargs):
    with (output / log_name).open("wb") as log:
        child = subprocess.Popen(cmd, stdout=log, stderr=log, **kwargs)
        try:
            yield child
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(10)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()


def wait_for(probe, child, timeout=4):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        assert child.poll() is None, child.returncode
        try:
            if probe():
                return
        except OSError:
            pass
        time.sleep(.05)
    raise AssertionError("service did not start")


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


with tempfile.TemporaryDirectory(prefix="zlbench-test-ssh-") as work_dir:
    work = Path(work_dir)
    work.chmod(0o755)
    ui_dir = work / "controller"
    ui_dir.mkdir()
    os.chown(ui_dir, client.pw_uid, client.pw_gid)
    ui_dir.chmod(0o700)
    host_key = work / "host_key"
    client_key = ui_dir / "client_key"
    for key in (host_key, client_key):
        subprocess.run(["/usr/bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key)], check=True)
    os.chown(client_key, client.pw_uid, client.pw_gid)
    ssh_port = free_port()
    sshd_config = work / "sshd_config"
    sshd_config.write_text(
        f"ListenAddress 127.0.0.1\nPort {ssh_port}\nHostKey {host_key}\n"
        f"AuthorizedKeysFile {client_key}.pub\nPidFile {work / 'sshd.pid'}\n"
        "PermitRootLogin prohibit-password\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n"
        "UsePAM no\nStrictModes no\nPermitUserRC no\nDisableForwarding yes\n"
    )
    if recover_clock:
        tools = work / "bin"
        tools.mkdir()
        counter = work / "clock-attempts"
        date = tools / "date"
        date.write_text(
            "#!/bin/sh\n"
            f'count=0\n[ ! -f "{counter}" ] || read -r count < "{counter}"\n'
            f'count=$((count + 1))\nprintf "%s\\n" "$count" > "{counter}"\n'
            '[ "$count" -gt 3 ] || exit 1\nexec /bin/date "$@"\n'
        )
        date.chmod(0o755)
        with sshd_config.open("a") as config_file:
            config_file.write(f"SetEnv PATH={tools}:/usr/bin:/bin\n")
    ssh_uri = f"ssh://root@127.0.0.1:{ssh_port}"
    config = work / "cluster.toml"
    config.write_text(
        f'[cluster]\nremote_bin = "{binary}"\n[[cluster.generators]]\nip = "{ssh_uri}"\n'
        'vips = ["127.0.0.1"]\n\n[soak]\ninterval_s = 1.0\n'
    )
    # The generator entry must use a real bound address, so select its VIP explicitly.
    sock_path = ui_dir / "agent.sock"
    env = {**os.environ, "HOME": str(ui_dir), "SSH_AUTH_SOCK": str(sock_path),
           "ZLBENCH_JOB_STORE": str(ui_dir / "jobs.jsonl"),
           "ZLBENCH_TARGET_ALLOWLIST": "127.0.0.1", "ZLBENCH_API_TOKEN": "ssh-live-fixture"}
    with (ThreadingHTTPServer(("127.0.0.1", 0), Peer) as peer,
          process(["/usr/sbin/sshd", "-D", "-e", "-f", str(sshd_config)], "sshd.log") as sshd,
          process(["/usr/bin/ssh-agent", "-D", "-a", str(sock_path)], "ssh-agent.log", env=env, **identity) as ssh_agent):
        def sshd_ready():
            with socket.create_connection(("127.0.0.1", ssh_port), timeout=.2):
                return True

        wait_for(sshd_ready, sshd)
        wait_for(sock_path.exists, ssh_agent)
        subprocess.run(["/usr/bin/ssh-add", str(client_key)], env=env, **identity, check=True, capture_output=True)
        peer.hits = 0
        peer.hit_lock = threading.Lock()
        check = subprocess.run(
            ["/usr/bin/ssh", "-nvv", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no",
             ssh_uri, "ip -o addr show"], env=env, **identity, capture_output=True,
        )
        (output / "ssh-connection.log").write_bytes(check.stderr)
        assert check.returncode == 0 and b"127.0.0.1/" in check.stdout, check.returncode
        threading.Thread(target=peer.serve_forever, daemon=True).start()
        ui_port = free_port()

        def api(path, body=None):
            request = Request(f"http://127.0.0.1:{ui_port}{path}",
                              data=None if body is None else json.dumps(body).encode(),
                              headers={"Authorization": "Bearer ssh-live-fixture", "Content-Type": "application/json"})
            try:
                with urlopen(request, timeout=8) as response:
                    return json.load(response)
            except HTTPError as exc:
                detail = exc.read().decode()
                raise AssertionError((path, exc.code, detail)) from exc

        with process([binary, "ui", "--host", "127.0.0.1", "--port", str(ui_port), "-C", str(config)],
                     "ssh-ui.log", cwd=ui_dir, env=env, **identity) as ui:
            wait_for(lambda: api("/api/status"), ui)
            spec = {"url": f"http://127.0.0.1:{peer.server_port}/", "connections": 2, "duration_s": 5,
                    "min_qps": 0, "max_p99_ms": 10000, "distributed": True, "proto": "h1",
                    "nodes": ["local", f"endpoint:{ssh_uri}@127.0.0.1"]}
            if soak_report:
                spec["scenario"] = "soak"
            if recover_clock:
                spec["duration_s"] = 37
            job = api("/api/v1/jobs", spec)
            seen = set()
            snapshot = None
            lost_clock = False
            until = time.monotonic() + (52 if recover_clock else 18)
            while time.monotonic() < until:
                status = api("/api/status")
                if not status["running"]:
                    break
                for node in status["live_endpoints"]:
                    if node["host"] == ssh_uri:
                        seen.add(node["state"])
                        if recover_clock and node["state"] == "measuring" and node["clock_status"] == "unverified":
                            lost_clock = True
                cluster = status["live_cluster"]
                clock_verified = any(node["host"] == ssh_uri and node.get("clock_probe_count", 0) >= 2 and
                                     node.get("clock_status") == "verified" for node in status["live_endpoints"])
                if cluster and cluster["endpoint_count"] == 2 and cluster["latency_sample_count"] and (not (clock_fault or recover_clock) or clock_verified):
                    snapshot = status
                time.sleep(.1)
            assert not status["running"], status
            assert {"scheduled", "warming_up", "measuring"} <= seen, seen
            assert snapshot, status
            if recover_clock:
                assert lost_clock and int(counter.read_text()) >= 5
            final = api(job["poll_url"])
            endpoints = api(job["poll_url"] + "/endpoints")
            assert final["sample_valid"] and final["sla_pass"], final
            assert len(endpoints) == 2 and all(node["success"] for node in endpoints), endpoints
            (output / "ssh-live.json").write_text(json.dumps(
                {"states": sorted(seen), "live": snapshot, "final": final, "endpoints": endpoints}, indent=2) + "\n")
            if soak_report:
                report = api(job["poll_url"] + "/soak")
                assert {node["host"] for node in report["endpoints"]} == {"local", ssh_uri}, report
                assert all(node["peak_rss_kb"] and node["peak_fds"] for node in report["endpoints"]), report
                (output / "ssh-soak.json").write_text(json.dumps(report, indent=2) + "\n")
            cancellable = api("/api/v1/jobs", {**spec, "duration_s": 10})
            until = time.monotonic() + 12
            while time.monotonic() < until:
                status = api("/api/status")
                if any(node["host"] == ssh_uri and node["state"] == "measuring"
                       and node["sample"] for node in status["live_endpoints"]):
                    break
                time.sleep(.1)
            else:
                raise AssertionError(status)
            assert api(f"/api/stop?job_id={cancellable['job_id']}", {})["status"] == "ok"
            until = time.monotonic() + 10
            while time.monotonic() < until:
                stopped = api(cancellable["poll_url"])
                if stopped["status"] != "RUNNING":
                    break
                time.sleep(.05)
            assert stopped["status"] == "CANCELLED" and not stopped["sample_valid"], stopped
            time.sleep(.4)
            with peer.hit_lock:
                final_hits = peer.hits
            time.sleep(.8)
            with peer.hit_lock:
                assert peer.hits == final_hits, (final_hits, peer.hits)
            (output / "ssh-cancelled.json").write_text(json.dumps(stopped, indent=2) + "\n")
        if clock_fault:
            with process([binary, "ui", "--host", "127.0.0.1", "--port", str(ui_port), "-C", str(config)],
                         "ssh-shifted-ui.log", cwd=ui_dir, env={**env, "LD_PRELOAD": clock_fault}, **identity) as ui:
                wait_for(lambda: api("/api/status"), ui)
                shifted = api("/api/v1/jobs", spec)
                rejection = None
                deadline = time.monotonic() + 18
                while time.monotonic() < deadline:
                    status = api("/api/status")
                    if not status["running"]:
                        break
                    if status["live_clock_out_of_budget"] and any(
                        node["host"] == ssh_uri and node.get("clock_probe_count", 0) >= 2 and
                        node["clock_status"] == "out_of_budget" for node in status["live_endpoints"]
                    ):
                        assert status["live_cluster"] is None, status
                        rejection = status
                    time.sleep(.1)
                final = api(shifted["poll_url"])
                assert rejection and final["validity_reason"] == "generator_clock_skew" and not final["sla_pass"], final
                (output / "ssh-near-limit.json").write_text(json.dumps(
                    {"live": rejection, "final": final}, indent=2) + "\n")
        peer.shutdown()
print("SSH_LIVE_RESULT=PASS")
if recover_clock:
    print("ZLBENCH_SSH_CLOCK_RECOVERY_RESULT=PASS")
