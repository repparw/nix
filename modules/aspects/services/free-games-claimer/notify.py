import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile

MAX_JSON = 4 * 1024 * 1024


def changes(gog, previous):
    state = previous.copy()
    lines = []
    for user, games in gog.items():
        if not isinstance(games, dict):
            continue
        for game, entry in games.items():
            status = entry.get("status") if isinstance(entry, dict) else None
            if not isinstance(status, str) or status in ("existed", "unknown"):
                continue
            key = f"gog|{user}|{game}"
            state[key] = status
            if previous.get(key) == status:
                continue
            title = entry.get("title") or game
            url = entry.get("url") or ""
            if status == "claimed":
                lines.append(f"✅ gog: {title} — {url}")
            else:
                lines.append(f"⚠️ gog: {title} ({status}) — {url}")
    return lines, state


def read_file(path, limit=MAX_JSON, *, tail=False):
    # Reject links on both claimer-controlled components, even during a rename.
    directory = os.open(path.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fd = os.open(
            path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory
        )
    finally:
        os.close(directory)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError(path.name)
        if tail:
            stream.seek(max(0, info.st_size - limit))
        data = stream.read(limit + 1)
        if len(data) > limit:
            raise ValueError(path.name)
        return data


def report(lines):
    header = "**free-games-claimer**"
    message = header
    for line in lines:
        line = line.replace("\0", "�").encode(errors="replace").decode()
        if len(line) > 850:
            line = line[:800] + "… (truncated; see claim database)"
        if len(message) + len(line) + 1 > 900:
            subprocess.run(["discord-notify", "post", message], check=True)
            message = header
        message += "\n" + line
    if message != header:
        subprocess.run(["discord-notify", "post", message], check=True)


def main():
    root = Path(os.environ["FGC_STATE_DIR"])
    history = Path(os.environ["FGC_NOTIFY_STATE_DIR"]) / "notify-state.json"
    logs = root / "logs"
    lines = []
    result = os.environ["MONITOR_SERVICE_RESULT"]
    if result != "success":
        lines.append(
            f"Claimer service finished with {result} (exit {os.getenv('MONITOR_EXIT_STATUS', 'unknown')})."
        )
    try:
        attempt, status = read_file(logs / "gog.status", 64).decode().split()
        if attempt != os.environ["MONITOR_INVOCATION_ID"] or not re.fullmatch(
            r"pending|[0-9]{1,3}", status
        ):
            raise ValueError("invalid or stale status")
        if status != "0":
            lines.append(
                f"Store gog run failed (status {status}). Check the free-games-claimer service journal and gog.log."
            )
            log = read_file(logs / "gog.log", 128 * 1024, tail=True).lower()
            recovery = "rerun with FGC_ENABLE_VNC=1 and SHOW=1, tunnel ssh -N -L 5900:127.0.0.1:5900 pi, and connect a VNC viewer."
            if b"not signed in anymore" in log or b"headed login required" in log:
                lines.append(f"gog needs login: {recovery}")
            if b"captcha" in log:
                lines.append(f"gog encountered a captcha: {recovery}")
    except (OSError, ValueError):
        lines.append("Missing or invalid GOG status or log for this run.")
    # Send failure details even when a killed writer left truncated JSON.
    try:
        try:
            previous = json.loads(read_file(history))
        except FileNotFoundError:
            previous = {}
        if not isinstance(previous, dict) or not all(
            isinstance(v, str) for v in previous.values()
        ):
            raise ValueError("invalid history")
        gog = json.loads(read_file(root / "data/gog.json"))
        if not isinstance(gog, dict):
            raise ValueError("invalid database")
        claims, state = changes(gog, previous)
        encoded = json.dumps(state, ensure_ascii=False).encode()
        if len(encoded) > MAX_JSON:
            raise ValueError("notification history too large")
    except (OSError, ValueError, RecursionError):
        lines.append(
            "Cannot process gog.json or notify-state.json. Notification history preserved."
        )
        report(lines)
        raise
    report(lines + claims)
    if state != previous:
        with tempfile.NamedTemporaryFile(
            dir=history.parent, delete_on_close=False
        ) as tmp:
            tmp.write(encoded)
            tmp.flush()
            os.fsync(tmp.fileno())
            os.replace(tmp.name, history)


if __name__ == "__main__":
    main()
