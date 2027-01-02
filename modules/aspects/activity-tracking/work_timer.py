"""Local work timer and ActivityWatch presence watcher."""

import fcntl
import json
import os
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from contextlib import contextmanager
from datetime import datetime, timedelta
from pathlib import Path

BASE = Path(
    os.environ.get("STATE_DIRECTORY")
    or Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state"))
    / "work-timer"
)
STATE_PATH = BASE / "state.json"
LOG_PATH = BASE / "sessions.jsonl"
LOCK_PATH = BASE / "state.lock"
BREAK_SECONDS = int(os.environ.get("WORK_TIMER_BREAK_SECONDS", "2700"))
BREAK_TARGET = int(os.environ.get("WORK_TIMER_BREAK_TARGET", "420"))
SHIFT_SECONDS = int(os.environ.get("WORK_TIMER_SHIFT_SECONDS", "14400"))
DAEMON_INTERVAL = 10
WATCH_POLL_SECONDS = 1
WATCH_REFRESH_SECONDS = 30
AW_URL = "http://127.0.0.1:5600"


def work_day_start(timestamp):
    local = datetime.fromtimestamp(timestamp)
    boundary = local.replace(hour=5, minute=0, second=0, microsecond=0)
    return boundary if local >= boundary else boundary - timedelta(days=1)


def local_day(timestamp):
    return work_day_start(timestamp).date().isoformat()


def seconds_in_work_day(start, end, day_start):
    """Clip an interval for reporting without splitting the session log."""
    day_end = (day_start + timedelta(days=1)).timestamp()
    return max(0, min(end, day_end) - max(start, day_start.timestamp()))


def default_state(now=None):
    now = time.time() if now is None else now
    return {
        "state": "off",
        "updated_at": now,
        "started_at": None,
        "stretch_seconds": 0,
        "today_work_seconds": 0,
        "today_break_seconds": 0,
        "today_active_seconds": 0,
        "break_notified": False,
        "day_clock_in_at": None,
        "midday_cued": False,
        "midday_visible": False,
        "presence": None,
    }


def load_state(now=None):
    state = default_state(now)
    try:
        loaded = json.loads(STATE_PATH.read_text())
        if isinstance(loaded, dict):
            state.update(loaded)
            state.pop("day", None)
    except (OSError, ValueError):
        pass
    return state


def save_state(state):
    BASE.mkdir(parents=True, exist_ok=True, mode=0o700)
    tmp = STATE_PATH.with_suffix(".tmp")
    # Older readers assume missing day means today and skip rollover after a rollback.
    saved = dict(state, day=local_day(state["updated_at"]))
    tmp.write_text(json.dumps(saved, sort_keys=True) + "\n")
    tmp.chmod(0o600)
    tmp.replace(STATE_PATH)


@contextmanager
def state_lock():
    BASE.mkdir(parents=True, exist_ok=True, mode=0o700)
    with LOCK_PATH.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def record(event, now):
    BASE.mkdir(parents=True, exist_ok=True, mode=0o700)
    with LOG_PATH.open("a") as log:
        log.write(json.dumps({"at": now, **event}, sort_keys=True) + "\n")
    LOG_PATH.chmod(0o600)


def seconds_today(state, now, mode):
    day_start = work_day_start(now)
    key = "today_work_seconds" if mode == "working" else "today_break_seconds"
    same_day = local_day(state["updated_at"]) == day_start.date().isoformat()
    total = state[key] if same_day else 0
    if state["state"] == mode and state.get("started_at") is not None:
        total += seconds_in_work_day(state["started_at"], now, day_start)
    return total


def logged_today(state, now):
    return int(seconds_today(state, now, "working"))


def elapsed_today(state, now):
    return int(
        seconds_today(state, now, "working") + seconds_today(state, now, "break")
    )


def active_today(state, now):
    if local_day(state["updated_at"]) != local_day(now):
        return 0
    return int(state["today_active_seconds"])


def daily_summary(state, now):
    def duration(seconds):
        minutes = int(seconds // 60)
        return f"{minutes // 60}h {minutes % 60}m"

    return f"elapsed {duration(elapsed_today(state, now))}, active {duration(active_today(state, now))}"


def tick(state, now, presence=None):
    # A daemon probe can finish after a newer keypress has saved the state.
    if now < state["updated_at"]:
        return state
    previous = state["updated_at"]
    if local_day(previous) != local_day(now):
        state.update(
            today_work_seconds=0,
            today_break_seconds=0,
            today_active_seconds=0,
            day_clock_in_at=None,
            midday_cued=False,
            midday_visible=False,
        )
    if state["state"] == "working" and presence != "away":
        state["stretch_seconds"] += now - previous
        state["today_active_seconds"] += seconds_in_work_day(
            previous, now, work_day_start(now)
        )
    state["updated_at"] = now
    clock_in = state.get("day_clock_in_at")
    if (
        clock_in is not None
        and not state.get("midday_cued")
        and now >= clock_in + SHIFT_SECONDS
    ):
        state["midday_cued"] = True
        if state["state"] != "off":
            state["midday_visible"] = True
    return state


def transition(state, action, now):
    state = tick(dict(state), now, state.get("presence"))
    current = state["state"]
    targets = {
        ("work-toggle", "off"): "working",
        ("work-toggle", "working"): "off",
        ("work-toggle", "break"): "off",
        ("break-toggle", "working"): "break",
        ("break-toggle", "break"): "working",
    }
    target = targets.get((action, current))
    if target is None:
        return state, []
    events = []
    if current != "off" and state.get("started_at") is not None:
        kind = "work" if current == "working" else "break"
        duration = max(0, int(now - state["started_at"]))
        events.append({"kind": kind, "duration_seconds": duration})
        state[f"today_{kind}_seconds"] = seconds_today(state, now, current)
    state.update(
        state=target,
        started_at=None if target == "off" else now,
        stretch_seconds=0,
        break_notified=False,
    )
    if target == "off":
        state["midday_visible"] = False
    else:
        if target == "working" and state.get("day_clock_in_at") is None:
            state["day_clock_in_at"] = now
        events.append({"kind": "work-start" if target == "working" else "break-start"})
    return state, events


def run(command, timeout=2):
    try:
        return subprocess.run(
            command, capture_output=True, text=True, timeout=timeout, check=False
        ).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def aw_request(path, payload=None, method="GET"):
    data = None if payload is None else json.dumps(payload).encode()
    headers = {} if payload is None else {"Content-Type": "application/json"}
    req = urllib.request.Request(
        f"{AW_URL}{path}", data=data, headers=headers, method=method
    )
    return urllib.request.urlopen(req, timeout=2).read()


def session_locked():
    session_id = (
        os.environ.get("XDG_SESSION_ID")
        or run(
            ["loginctl", "show-user", str(os.getuid()), "--property=Display", "--value"]
        ).strip()
    )
    if not session_id:
        return False
    return (
        run(
            ["loginctl", "show-session", session_id, "--property=LockedHint", "--value"]
        ).strip()
        == "yes"
    )


def all_outputs_off(raw_json=None):
    raw = run(["niri", "msg", "-j", "outputs"]) if raw_json is None else raw_json
    try:
        outputs = json.loads(raw) if raw else None
    except ValueError:
        return False
    return (
        isinstance(outputs, dict)
        and bool(outputs)
        and all(
            isinstance(out, dict)
            and (out.get("current_mode") is None or out.get("logical") is None)
            for out in outputs.values()
        )
    )


def mic_active(sources_json=None, outputs_json=None):
    try:
        outputs = json.loads(
            run(["pactl", "-f", "json", "list", "source-outputs"])
            if outputs_json is None
            else outputs_json
        )
        captures = [
            stream.get("source")
            for stream in outputs
            if isinstance(stream, dict)
            and not stream.get("corked", False)
            and stream.get("properties", {}).get("media.name") != "Peak detect"
        ]
        if not captures:
            return False
        sources = json.loads(
            run(["pactl", "-f", "json", "list", "sources"])
            if sources_json is None
            else sources_json
        )
    except (ValueError, TypeError):
        return False
    source_names = {
        s.get("index"): s.get("name", "") for s in sources if isinstance(s, dict)
    }
    for source in captures:
        src_name = source_names.get(source, "")
        if src_name and not src_name.endswith(".monitor"):
            return True
    return False


def is_afk():
    bucket = f"aw-watcher-afk_{socket.gethostname()}"
    try:
        events = json.loads(aw_request(f"/api/0/buckets/{bucket}/events?limit=1"))
    except (OSError, ValueError, urllib.error.URLError):
        return False
    return bool(events) and events[-1].get("data", {}).get("status") == "afk"


def derive_presence(signals):
    locked, mic, afk = (
        bool(signals["locked"]),
        bool(signals["mic_active"]),
        bool(signals["afk"]),
    )
    if locked:
        status = "away"
    elif mic:
        status = "in-call"
    elif afk:
        status = "away"
    else:
        status = "present"
    return {"status": status, "locked": locked, "mic_active": mic, "afk": afk}


def heartbeat(event):
    host = socket.gethostname()
    bucket = f"/api/0/buckets/aw-watcher-presence_{host}"
    payload = {
        "timestamp": datetime.now().astimezone().isoformat(),
        "duration": 0,
        "data": event,
    }
    path = f"{bucket}/heartbeat?pulsetime=25"
    try:
        try:
            aw_request(path, payload, method="POST")
        except urllib.error.HTTPError as err:
            if err.code != 404:
                raise
            aw_request(
                bucket,
                {
                    "client": "aw-watcher-presence",
                    "type": "presence",
                    "hostname": host,
                    "name": "Presence",
                },
                method="POST",
            )
            aw_request(path, payload, method="POST")
        return True
    except OSError:
        return False


def display_status(state, now, presence=None):
    ticked = tick(dict(state), now, presence)
    mode = ticked["state"]
    alt = mode
    if mode == "working":
        stretch = int(ticked["stretch_seconds"] // 60)
        total = elapsed_today(ticked, now)
        if ticked["stretch_seconds"] >= BREAK_SECONDS and presence not in (
            "in-call",
            "away",
        ):
            alt = "break-due"
        if ticked.get("midday_visible"):
            alt = "midday-due"
        midday = " · 4h" if ticked.get("midday_visible") else ""
        text = f"W {stretch}m · {total // 3600}.{(total % 3600) // 360}h{midday}"
        tooltip = f"Working; current stretch {stretch}m; {daily_summary(ticked, now)}"
    elif mode == "break":
        started = ticked.get("started_at")
        elapsed = int(max(0, now - (now if started is None else started)) // 60)
        text = f"B {elapsed:02d}m" + ("+" if elapsed >= BREAK_TARGET // 60 else "")
        tooltip = f"Break {elapsed}m of {BREAK_TARGET // 60}m target; {daily_summary(ticked, now)}"
    else:
        text, tooltip, alt = "", "Work timer off", "off"
    return {"text": text, "alt": alt, "tooltip": tooltip}


def maybe_notify_break(state, presence):
    if (
        state["state"] != "working"
        or state["stretch_seconds"] < BREAK_SECONDS
        or presence != "present"
        or state.get("break_notified")
    ):
        return
    try:
        result = subprocess.run(
            [
                "notify-send",
                "--app-name=Work timer",
                "Time for a break",
                "Use your break key when you’re ready.",
            ],
            check=False,
            timeout=2,
        )
    except (OSError, subprocess.TimeoutExpired):
        return
    if result.returncode == 0:
        state["break_notified"] = True


def daemon_step(now, presence_event=None):
    if presence_event is None:
        presence_event = derive_presence(
            {
                "locked": session_locked() or all_outputs_off(),
                "mic_active": mic_active(),
                "afk": is_afk(),
            }
        )
    heartbeat(presence_event)
    presence = presence_event["status"]
    with state_lock():
        before = load_state(now)
        state = tick(dict(before), now, presence)
        state["presence"] = presence
        maybe_notify_break(state, presence)
        day_changed = local_day(state["updated_at"]) != local_day(before["updated_at"])
        changed = day_changed or any(
            state[k] != before.get(k)
            for k in (
                "state",
                "day_clock_in_at",
                "midday_cued",
                "midday_visible",
                "presence",
            )
        )
        if not STATE_PATH.exists() or state["state"] != "off" or changed:
            save_state(state)
    return state


def watch():
    last_emit = 0.0
    last_mtime = object()
    last_encoded = None
    while True:
        now_mono = time.monotonic()
        try:
            mtime = STATE_PATH.stat().st_mtime_ns
        except OSError:
            mtime = None
        if mtime != last_mtime or now_mono - last_emit >= WATCH_REFRESH_SECONDS:
            state = load_state()
            encoded = json.dumps(
                display_status(state, time.time(), state.get("presence")),
                separators=(",", ":"),
            )
            if encoded != last_encoded:
                print(encoded, flush=True)
                last_encoded = encoded
            last_emit = now_mono
            last_mtime = mtime
        time.sleep(WATCH_POLL_SECONDS)


def main():
    command = sys.argv[1] if len(sys.argv) > 1 else "status"
    if command == "daemon":
        while True:
            daemon_step(time.time())
            time.sleep(DAEMON_INTERVAL)
    elif command == "watch":
        watch()
    elif command == "status":
        now = time.time()
        state = load_state(now)
        tick(state, now, state.get("presence"))
        today = daily_summary(state, now)
        clock_in = state.get("day_clock_in_at")
        if clock_in is None:
            shift, clock_in_text = "4h check-in not started", "not set"
        else:
            elapsed = max(0, int((now - clock_in) // 60))
            remaining = max(0, int((clock_in + SHIFT_SECONDS - now) // 60))
            shift = f"4h check-in elapsed {elapsed // 60}h {elapsed % 60}m, remaining {remaining // 60}h {remaining % 60}m"
            clock_in_text = datetime.fromtimestamp(clock_in).strftime("%H:%M")
        print(
            f"{state['state']}: stretch {int(state['stretch_seconds'] // 60)}m; {today}; clock-in {clock_in_text}; {shift}"
        )
    elif command in ("work-toggle", "break-toggle"):
        with state_lock():
            now = time.time()
            state, events = transition(load_state(now), command, now)
            for event in events:
                record(event, now)
            save_state(state)
    else:
        raise SystemExit(
            "Usage: work-timer {work-toggle|break-toggle|status|watch|daemon}"
        )


if __name__ == "__main__":
    main()
