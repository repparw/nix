"""Run with python3 on Linux. Only the isolated server sees synthetic hooks."""

import json
import os
from pathlib import Path
import argparse
import socket
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError
from urllib.request import urlopen

ORIGIN = "http://127.0.0.1:41411"


def check(root, source, exercise):
    home = root / ".t3"
    if not home.exists():
        (home / "workflows").mkdir(parents=True)
        (home / "userdata").mkdir()
        (home / "userdata/settings.json").write_text('{"workflowsEnabled":true}')
        (home / "workflows/test.mts").write_text(source)
    env = {
        "HOME": str(root),
        "PATH": os.environ["PATH"],
        "T3CODE_TELEMETRY_ENABLED": "false",
    }

    def cli(*args, as_json=True):
        command = ["t3", "workflow", *args, "--base-dir", home]
        if as_json:
            command.append("--json")
        result = subprocess.check_output(
            command,
            cwd=root,
            env=env,
            stderr=subprocess.PIPE,
            timeout=10,
        )
        return json.loads(result) if as_json else None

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

        def post(payload, reject=False):
            data = json.dumps(payload).encode()
            try:
                with urlopen(ORIGIN + hook["path"], data, timeout=5) as response:
                    assert response.status == 202 and not reject
                    return json.load(response)["runId"]
            except HTTPError as error:
                with error:
                    assert reject and 400 <= error.code < 500, error.code

        return exercise(hook["workflow"], post, cli)
    finally:
        server.terminate()
        server.wait(timeout=10)


def isolated(exercise, prepare=None):
    parser = argparse.ArgumentParser(
        description="Test a trusted local workflow in a temporary T3 home."
    )
    parser.add_argument("workflow", type=Path)
    parser.add_argument("--isolated", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if not args.isolated:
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
                sys.argv[0],
                str(args.workflow),
                "--isolated",
            ],
        )
    if [n for i, n in socket.if_nameindex()] != ["lo"]:
        raise RuntimeError("test requires an isolated network namespace")
    source = args.workflow.read_text()
    if prepare:
        source = prepare(source)
    with tempfile.TemporaryDirectory() as directory:
        # An optional continuation runs after a full restart with the same store.
        replay = check(Path(directory), source, exercise)
        if replay is not None:
            check(Path(directory), source, replay)
