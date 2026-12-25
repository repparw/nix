"""Run with python3 on Linux. Only the isolated server sees synthetic hooks."""

import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError
from urllib.request import urlopen

WORKFLOW = Path(__file__).parents[1] / "aspects/ai/t3code-coredump.mts"
ORIGIN = "http://127.0.0.1:41411"


def alert(host="alpha", status="firing", start="2026-12-22T15:00:00Z"):
    return {
        "labels": {
            "alertname": "fleet_cloud_coredump",
            "service": "systemd-coredump",
            "host": host,
            "agent_triage": "true",
        },
        "fingerprint": ("a" if host == "alpha" else "b") * 16,
        "startsAt": start,
        "status": status,
    }


def check(root):
    home = root / ".t3"
    (home / "workflows").mkdir(parents=True)
    (home / "userdata").mkdir()
    (home / "userdata/settings.json").write_text('{"workflowsEnabled":true}')
    shutil.copy(WORKFLOW, home / "workflows")
    env = {
        "HOME": str(root),
        "PATH": os.environ["PATH"],
        "T3CODE_TELEMETRY_ENABLED": "false",
    }

    def cli(*args):
        return json.loads(
            subprocess.check_output(
                ["t3", "workflow", *args, "--base-dir", home, "--json"],
                cwd=root,
                env=env,
                stderr=subprocess.PIPE,
                timeout=10,
            )
        )

    server = subprocess.Popen(
        [
            "t3",
            "--mode",
            "desktop",
            "--no-browser",
            "--host",
            "127.0.0.1",
            "--port",
            "41411",
            "--base-dir",
            home,
        ],
        cwd=root,
        env=env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    try:
        for _ in range(20):
            if server.poll() is not None:
                raise RuntimeError("isolated server exited")
            time.sleep(0.3)
            if not (home / "userdata/server-owner.sqlite").exists():
                continue
            try:
                hooks = cli("hooks")
            except subprocess.CalledProcessError:
                continue  # The CLI cannot connect until the server publishes its endpoint.
            if hooks:
                break
        else:
            raise TimeoutError("isolated workflow did not register")
        (hook,) = hooks
        assert hook["workflow"] == "fleet-coredump-review"

        def post(*alerts, reject=False, **extra):
            data = json.dumps({"alerts": alerts, **extra}).encode()
            try:
                with urlopen(ORIGIN + hook["path"], data, timeout=5) as response:
                    assert response.status == 202 and not reject
                    return json.load(response)["runId"]
            except HTTPError as error:
                with error:
                    assert reject and 400 <= error.code < 500, error.code

        def completed(run):
            for _ in range(10):
                row = next(x for x in cli("list") if x["runId"] == run)
                if row["status"] == "completed":
                    assert row["version"] == 1
                    return row["result"]
                assert row["status"] == "running", row["status"]
                time.sleep(0.1)
            raise TimeoutError("workflow did not complete")

        first = alert()
        run = post(first)
        (result,) = completed(run)
        assert result["host"] == "alpha" and result["status"] == "firing"
        assert result["from"] == "2026-12-22T14:45:00.000Z"
        assert result["to"] == first["startsAt"].replace("Z", ".000Z")
        assert 'host="alpha"' in result["expr"] and "wine64-preloade" in result["expr"]
        assert post(dict(first, annotations={"summary": "ignored"})) == run
        second = alert("pi")
        group = post(first, second)
        assert post(second, first) == group
        assert [r["host"] for r in completed(group)] == ["pi"]
        resolved = alert(status="resolved")
        assert completed(post(resolved))[0]["status"] == "resolved"
        late = post(first, second, second)
        assert late == group
        new = alert(start="2026-12-22T17:00:00Z")
        assert [r["to"] for r in completed(post(first, new))] == [
            "2026-12-22T17:00:00.000Z"
        ]
        post(alert("unknown"), reject=True)
        post(dict(first, status="invalid"), reject=True)
        post(dict(first, startsAt="yesterday"), reject=True)
        post(first, dict(first, labels=second["labels"]), reject=True)
        post(first, truncatedAlerts=1, reject=True)
        post(dict(first, fingerprint="invalid"), reject=True)
        assert len(cli("list")) == 4
        print(
            "fleet-coredump-review v1: 4 completed runs, retries deduplicated, invalid groups rejected"
        )
    finally:
        server.terminate()
        server.wait(timeout=10)


if __name__ == "__main__":
    if len(sys.argv) == 1:
        os.execvp(
            "unshare",
            [
                "unshare",
                "--user",
                "--map-root-user",
                "--net",
                "sh",
                "-ec",
                'ip link set lo up; exec "$@"',
                "sh",
                sys.executable,
                __file__,
                "isolated",
            ],
        )
    if sys.argv[1:] != ["isolated"] or [n for i, n in socket.if_nameindex()] != ["lo"]:
        raise RuntimeError("test requires an isolated network namespace")
    with tempfile.TemporaryDirectory() as directory:
        check(Path(directory))
