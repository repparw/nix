#!/usr/bin/env python3
"""Launch Helium only when a Browse MCP tool is called.

This shim sits between the MCP client and `browse mcp`. Protocol handshakes
and discovery (`initialize`, `tools/list`, `ping`, notifications) pass straight
through without launching Helium. Any `tools/call` (including `status` and
`tabs`) runs `ensure_browser()` first so the relay and Helium's browse profile
are up before the request is forwarded.
"""

import fcntl
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import time


def needs_browser(line):
    try:
        request = json.loads(line)
    except (ValueError, UnicodeDecodeError):
        return False
    if not isinstance(request, dict) or request.get("method") != "tools/call":
        return False
    params = request.get("params")
    return isinstance(params, dict) and isinstance(params.get("name"), str)


def connected(browse):
    try:
        result = subprocess.run(
            [browse, "status", "--json"], capture_output=True, timeout=2
        )
        return json.loads(result.stdout).get("connected") is True
    except (OSError, ValueError, AttributeError, subprocess.TimeoutExpired):
        return False


def profile_running(profile_dir):
    lock = Path(profile_dir) / "SingletonLock"
    try:
        target = os.readlink(lock)
    except OSError:
        return False
    host, sep, pid_text = target.rpartition("-")
    if not sep or host != socket.gethostname() or not pid_text.isdigit():
        return False
    pid = int(pid_text)
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    try:
        cmdline = Path(f"/proc/{pid}/cmdline").read_bytes()
    except OSError:
        return False
    return b"helium" in cmdline.lower()


def runtime_dir():
    return os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"


def launch_helium(helium, systemd_run):
    if os.environ.get("WAYLAND_DISPLAY") or os.environ.get("DISPLAY"):
        subprocess.Popen(
            [helium],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        return

    # Some MCP clients strip the display and session bus variables. The user
    # manager already has the active desktop's environment.
    subprocess.run(
        [systemd_run, "--user", "--quiet", "--collect", "--service-type=exec", helium],
        env={**os.environ, "XDG_RUNTIME_DIR": runtime_dir()},
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        timeout=5,
        check=True,
    )


def ensure_browser(browse, helium, profile_dir, systemd_run):
    if connected(browse):
        return
    runtime = Path(runtime_dir())
    runtime.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (runtime / "browse-helium.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if connected(browse):
            return
        # Start the relay before checking Helium so an already-running
        # browser can reconnect and a newly launched one finds it listening.
        try:
            subprocess.run(
                [browse, "tabs"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=8,
            )
        except (OSError, subprocess.TimeoutExpired):
            pass
        if connected(browse):
            return
        if not profile_running(profile_dir):
            try:
                launch_helium(helium, systemd_run)
            except (OSError, subprocess.SubprocessError) as error:
                print(f"browse-mcp: could not start Helium: {error}", file=sys.stderr)
                return
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            if connected(browse):
                return
            time.sleep(0.4)
        print(
            "browse-mcp: Helium's Browse extension did not reconnect", file=sys.stderr
        )


def main():
    browse, helium, profile_dir, systemd_run = sys.argv[1:]
    child = subprocess.Popen(
        [browse, "mcp"],
        stdin=subprocess.PIPE,
        stdout=sys.stdout.buffer,
        stderr=sys.stderr.buffer,
    )
    try:
        for line in sys.stdin.buffer:
            if needs_browser(line):
                ensure_browser(browse, helium, profile_dir, systemd_run)
            try:
                child.stdin.write(line)
                child.stdin.flush()
            except BrokenPipeError:
                break
    finally:
        child.stdin.close()
    return child.wait()


if __name__ == "__main__":
    sys.exit(main())
