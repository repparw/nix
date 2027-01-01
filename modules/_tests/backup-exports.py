"""A failed sibling must not suppress other native exports."""

import json
from pathlib import Path
import runpy
import subprocess
import sys
from threading import Barrier
from unittest.mock import patch

prepare = runpy.run_path(sys.argv[1])["prepare"]
commands = {
    "host": ["systemctl", "--wait", "start", "host.service"],
    "broken": ["false"],
    "container": ["systemctl", "--wait", "--machine=app", "start", "app.service"],
}
started = Barrier(len(commands), timeout=5)


def run(command, *, check):
    assert check
    started.wait()
    if command == commands["broken"]:
        raise subprocess.CalledProcessError(1, command)


report = Path("report.json")
with patch.object(subprocess, "run", side_effect=run) as invoked:
    prepare(commands, report)
for command in commands.values():
    invoked.assert_any_call(command, check=True)
result = json.loads(report.read_text())
assert result["status"] == "incomplete"
assert list(result["exports"]) == list(commands)
assert [item["status"] for item in result["exports"].values()] == [
    "complete",
    "failed",
    "complete",
]
