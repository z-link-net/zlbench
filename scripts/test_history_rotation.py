import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from urllib.request import Request, urlopen
from urllib.error import URLError

binary, output = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
output.mkdir(parents=True, exist_ok=True)

with tempfile.TemporaryDirectory(prefix="zlbench-rotation-") as directory:
    work = Path(directory)
    shim = work / "interrupt.so"
    subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror",
                    str(Path(__file__).with_name("fixtures") / "history_rotation_interrupt.c"), "-ldl", "-o", str(shim)], check=True)
    journal = work / "jobs.jsonl"
    seed = b"".join((json.dumps({"job_id": f"job-{1100 + index}", "project": "old",
                                 "status": "COMPLETED", "padding": "x" * 70000}) + "\n").encode()
                    for index in range(16))
    journal.write_bytes(seed)
    with socket.socket() as spare:
        spare.bind(("127.0.0.1", 0))
        port = spare.getsockname()[1]
    address = f"http://127.0.0.1:{port}"
    token = "rotation-fixture"
    args = [str(binary), "ui", "--host", "127.0.0.1", "--port", str(port)]
    env = {**os.environ, "ZLBENCH_JOB_STORE": str(journal), "ZLBENCH_API_TOKEN": token,
           "ZLBENCH_TARGET_ALLOWLIST": "127.0.0.1"}

    def request(path, data=None):
        req = Request(address + path, data=data, headers={"Authorization": "Bearer " + token,
                                                          "Content-Type": "application/json"})
        with urlopen(req, timeout=4) as response:
            return json.load(response)

    def wait_ready():
        for _ in range(60):
            try:
                return request("/api/status")
            except (URLError, OSError):
                time.sleep(.05)
        raise AssertionError("WebUI did not become ready")

    payload = json.dumps({"url": "http://127.0.0.1:1/", "duration_s": .3,
                          "connections": 1, "proto": "h1"}).encode()
    with (output / "killed.log").open("wb") as log, subprocess.Popen(
            args, env={**env, "LD_PRELOAD": str(shim)}, cwd=work, stdout=log, stderr=log) as ui:
        try:
            wait_ready()
            try:
                request("/api/v1/jobs", payload)
            except (URLError, OSError):
                pass
            assert ui.wait(timeout=5) == -signal.SIGKILL
        finally:
            if ui.poll() is None:
                ui.terminate()
    assert journal.read_bytes().startswith(seed)
    partials = list(work.glob("jobs.jsonl.rotate.*"))
    assert len(partials) == 1 and partials[0].stat().st_size == 1

    with (output / "restart.log").open("wb") as log, subprocess.Popen(
            args, env=env, cwd=work, stdout=log, stderr=log) as ui:
        try:
            wait_ready()
            before = request("/api/v1/jobs")
            assert {item["job_id"] for item in before if item["project"] == "old"} == {
                f"job-{1100 + index}" for index in range(16)}
            request("/api/v1/jobs", payload)
            after = [json.loads(row) for row in journal.read_text().splitlines()]
            assert after and after[-1]["job_id"] == "job-1117"
            assert any(item["job_id"] == "job-1115" for item in after)
            assert journal.stat().st_size < len(seed)
        finally:
            ui.terminate()
            ui.wait(timeout=5)

print("ZLBENCH_JOB_ROTATION_INTERRUPT_RESULT=PASS")
