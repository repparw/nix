#!/usr/bin/env python3
"""Launch Helium only when a Browse MCP tool needs the browser.

This shim sits between the MCP client and `browse mcp`. Read-only calls
(initialize, tools/list, status) never launch Helium, but a `status`
response reporting `paired-offline` is annotated so agents read it as
"Helium is asleep", not as broken or unpaired: the next browser-action
call (execute, tabs, navigate, ...) launches Helium and waits for its
extension to reconnect before the request is forwarded.
"""
import fcntl
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
from threading import Lock, Thread
import time


ASLEEP_MARKER = "Helium is asleep"
ASLEEP_NOTE = (
    f"{ASLEEP_MARKER} (paired-offline), not broken or unpaired. autoLaunch is "
    "available: the next browser-action call (execute, tabs, navigate, "
    "snapshot, ...) through this wrapper launches Helium and waits for its "
    "extension to reconnect, so make that call instead of stopping. "
    "`status` alone never launches Helium."
)


def needs_browser(line):
    try:
        request = json.loads(line)
    except (ValueError, UnicodeDecodeError):
        return False
    if not isinstance(request, dict) or request.get("method") != "tools/call":
        return False
    params = request.get("params")
    if not isinstance(params, dict):
        return False
    name = params.get("name")
    return isinstance(name, str) and name != "status"


def _annotate_payload(payload):
    """Append the asleep/autoLaunch note to a paired-offline status payload."""
    if not isinstance(payload, dict):
        return False
    if payload.get("pairingState") != "paired-offline" or payload.get("connected") is True:
        return False
    changed = False
    for owner in (payload, payload.get("extension")):
        if not isinstance(owner, dict):
            continue
        next_step = owner.get("nextStep")
        if isinstance(next_step, str) and ASLEEP_MARKER not in next_step:
            owner["nextStep"] = f"{next_step} {ASLEEP_NOTE}" if next_step else ASLEEP_NOTE
            changed = True
    if "autoLaunch" not in payload:
        payload["autoLaunch"] = ASLEEP_NOTE
        changed = True
    return changed


def annotate_status_response(line, is_status):
    """Annotate a paired-offline `status` result; pass everything else through."""
    if not is_status:
        return line
    try:
        message = json.loads(line)
    except (UnicodeDecodeError, ValueError):
        return line
    if not isinstance(message, dict) or not isinstance(message.get("result"), dict):
        return line
    result = message["result"]
    changed = _annotate_payload(result.get("structuredContent"))
    content = result.get("content")
    if isinstance(content, list):
        for item in content:
            if not isinstance(item, dict) or not isinstance(item.get("text"), str):
                continue
            try:
                payload = json.loads(item["text"])
            except ValueError:
                continue
            if _annotate_payload(payload):
                item["text"] = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
                changed = True
    if not changed:
        return line
    return (json.dumps(message, ensure_ascii=False, separators=(",", ":")) + "\n").encode()


def track_status(line, pending, lock):
    try:
        request = json.loads(line)
    except (ValueError, UnicodeDecodeError):
        return
    if not isinstance(request, dict) or request.get("method") != "tools/call":
        return
    params = request.get("params")
    if not isinstance(params, dict) or params.get("name") != "status" or "id" not in request:
        return
    try:
        with lock:
            pending.add(request["id"])
    except TypeError:
        return


def pop_status(line, pending, lock):
    try:
        message = json.loads(line)
    except (UnicodeDecodeError, ValueError):
        return False
    if not isinstance(message, dict) or "id" not in message:
        return False
    try:
        with lock:
            was_pending = message["id"] in pending
            pending.discard(message["id"])
    except TypeError:
        return False
    return was_pending


def forward_output(stream, pending, lock):
    for line in stream:
        sys.stdout.buffer.write(annotate_status_response(line, pop_status(line, pending, lock)))
        sys.stdout.buffer.flush()


def connected(browse):
    try:
        result = subprocess.run([browse, "status", "--json"], capture_output=True, timeout=2)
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


def ensure_browser(browse, helium, profile_dir):
    if connected(browse):
        return
    runtime = Path(os.environ.get("XDG_RUNTIME_DIR", f"/tmp/browse-{os.getuid()}"))
    runtime.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (runtime / "browse-helium.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if connected(browse):
            return
        # Start the relay before checking Helium so an already-running
        # browser can reconnect and a newly launched one finds it listening.
        try:
            subprocess.run([browse, "tabs"], stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=8)
        except (OSError, subprocess.TimeoutExpired):
            pass
        if connected(browse):
            return
        if not profile_running(profile_dir):
            try:
                subprocess.Popen([helium], stdin=subprocess.DEVNULL,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                 start_new_session=True)
            except OSError as error:
                print(f"browse-mcp: could not start Helium: {error}", file=sys.stderr)
                return
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            if connected(browse):
                return
            time.sleep(0.4)
        print("browse-mcp: Helium's Browse extension did not reconnect", file=sys.stderr)


def main():
    browse, helium, profile_dir = sys.argv[1:]
    child = subprocess.Popen([browse, "mcp"], stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=sys.stderr.buffer)
    pending_status = set()
    pending_lock = Lock()
    pump = Thread(target=forward_output, args=(child.stdout, pending_status, pending_lock), daemon=True)
    pump.start()
    try:
        for line in sys.stdin.buffer:
            track_status(line, pending_status, pending_lock)
            if needs_browser(line):
                ensure_browser(browse, helium, profile_dir)
            try:
                child.stdin.write(line)
                child.stdin.flush()
            except BrokenPipeError:
                break
    finally:
        child.stdin.close()
    pump.join()
    return child.wait()


if __name__ == "__main__":
    sys.exit(main())
