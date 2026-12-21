import json
import os
import subprocess
import sys
import threading

# Substring of the dedicated mic PipeWire/Pulse source name (`pactl list short sources`).
# Empty matches any non-monitor, non-Bluetooth physical input source.
MIC_SOURCE = os.environ.get("MIC_SOURCE", "")
AMBIENT_LEVEL = os.environ.get("AMBIENT_LEVEL", "15")  # 1..20
ACTIVATE_DELAY_SECS = float(os.environ.get("ACTIVATE_DELAY_SECS", "2.0"))
RESTORE_DELAY_SECS = float(os.environ.get("RESTORE_DELAY_SECS", "3.0"))
IGNORE_APPS = [
    item.strip().lower()
    for item in os.environ.get("IGNORE_APPS", "").split(",")
    if item.strip()
]

CMD_AMBIENT = ["sonyctl", "ambient", AMBIENT_LEVEL]
CMD_ANC = ["sonyctl", "anc", "on"]
PACTL_TIMEOUT_SECS = 5.0
SONYCTL_TIMEOUT_SECS = 5.0

state_lock = threading.Lock()
sonyctl_lock = threading.Lock()
in_ambient = False
latest_mic_active = False
activating = False
restoring = False
activate_timer: threading.Timer | None = None
restore_timer: threading.Timer | None = None
sources_cache: dict[int, str] | None = None
sources_generation = 0


def pactl_json(*args: str) -> list[dict]:
    out = subprocess.check_output(
        ["pactl", "-f", "json", *args],
        text=True,
        timeout=PACTL_TIMEOUT_SECS,
    )
    return json.loads(out)


def invalidate_sources_cache() -> None:
    global sources_cache, sources_generation
    with state_lock:
        sources_cache = None
        sources_generation += 1


def get_sources(force_refresh: bool = False) -> dict[int, str]:
    global sources_cache
    with state_lock:
        if not force_refresh and sources_cache is not None:
            return sources_cache
        gen = sources_generation
    fetched = {s["index"]: s["name"] for s in pactl_json("list", "sources")}
    with state_lock:
        if sources_generation == gen:
            sources_cache = fetched
    return fetched


def is_ignored_app(props: dict) -> bool:
    if not IGNORE_APPS:
        return False
    app_name = str(props.get("application.name", "")).lower()
    binary = str(props.get("application.process.binary", "")).lower()
    return any(tok in app_name or tok in binary for tok in IGNORE_APPS)


def is_mic_active() -> bool:
    try:
        sources = get_sources()
        outputs = pactl_json("list", "source-outputs")
    except (
        subprocess.CalledProcessError,
        subprocess.TimeoutExpired,
        json.JSONDecodeError,
        KeyError,
    ) as exc:
        print(f"pactl query failed: {exc}", file=sys.stderr, flush=True)
        return False

    refreshed = False
    for stream in outputs:
        if stream.get("corked", False):
            continue

        props = stream.get("properties", {})
        if props.get("media.name") == "Peak detect":
            continue
        if is_ignored_app(props):
            continue

        src_index = stream.get("source")
        if src_index is not None and src_index not in sources and not refreshed:
            try:
                sources = get_sources(force_refresh=True)
            except (
                subprocess.CalledProcessError,
                subprocess.TimeoutExpired,
                json.JSONDecodeError,
                KeyError,
            ) as exc:
                print(f"pactl query failed: {exc}", file=sys.stderr, flush=True)
                return False
            refreshed = True

        src_name = sources.get(src_index, "")
        if not src_name or src_name.endswith(".monitor"):
            continue

        if MIC_SOURCE:
            if MIC_SOURCE in src_name:
                return True
        elif not src_name.startswith("bluez_input."):
            return True

    return False


def run_sonyctl(cmd: list[str]) -> bool:
    try:
        res = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=SONYCTL_TIMEOUT_SECS,
        )
    except subprocess.TimeoutExpired as exc:
        print(
            f"command {cmd} timed out after {exc.timeout}s",
            file=sys.stderr,
            flush=True,
        )
        return False
    if res.returncode != 0:
        msg = (res.stderr or res.stdout).strip()
        print(
            f"command {cmd} failed ({res.returncode}): {msg}",
            file=sys.stderr,
            flush=True,
        )
        return False
    return True


def _start_timer_locked(delay: float, callback) -> threading.Timer:
    timer = threading.Timer(delay, callback)
    timer.daemon = True
    timer.start()
    return timer


def _apply_ambient() -> None:
    global in_ambient, restore_timer, activating
    try:
        with sonyctl_lock:
            with state_lock:
                if in_ambient or not latest_mic_active:
                    return
            if not run_sonyctl(CMD_AMBIENT):
                return
            with state_lock:
                in_ambient = True
                if not latest_mic_active and restore_timer is None:
                    restore_timer = _start_timer_locked(RESTORE_DELAY_SECS, restore_anc)
            print(f"mic active -> Ambient ({AMBIENT_LEVEL})", flush=True)
    finally:
        with state_lock:
            activating = False


def _apply_anc() -> None:
    global in_ambient, activate_timer, activating, restoring
    activate_now = False
    try:
        with sonyctl_lock:
            with state_lock:
                if not in_ambient or latest_mic_active:
                    return
            if not run_sonyctl(CMD_ANC):
                return
            with state_lock:
                in_ambient = False
                if latest_mic_active and activate_timer is None and not activating:
                    if ACTIVATE_DELAY_SECS <= 0:
                        activating = True
                        activate_now = True
                    else:
                        activate_timer = _start_timer_locked(
                            ACTIVATE_DELAY_SECS, enter_ambient
                        )
            print("mic idle -> ANC on", flush=True)
    finally:
        with state_lock:
            restoring = False

    if activate_now:
        _apply_ambient()


def enter_ambient() -> None:
    global activate_timer, latest_mic_active, activating
    with state_lock:
        activate_timer = None
        if in_ambient or activating:
            return

    active = is_mic_active()
    with state_lock:
        latest_mic_active = active
        if in_ambient or not active or activating:
            return
        activating = True

    _apply_ambient()


def restore_anc() -> None:
    global restore_timer, latest_mic_active, restoring
    with state_lock:
        restore_timer = None
        if not in_ambient or restoring:
            return

    active = is_mic_active()
    with state_lock:
        latest_mic_active = active
        if not in_ambient or active or restoring:
            return
        restoring = True

    _apply_anc()


def sync_state() -> None:
    global activate_timer, restore_timer, latest_mic_active, activating
    active = is_mic_active()
    activate_now = False

    with state_lock:
        latest_mic_active = active
        if active:
            if restore_timer is not None:
                restore_timer.cancel()
                restore_timer = None
            if not in_ambient and activate_timer is None and not activating:
                if ACTIVATE_DELAY_SECS <= 0:
                    activating = True
                    activate_now = True
                else:
                    activate_timer = _start_timer_locked(
                        ACTIVATE_DELAY_SECS, enter_ambient
                    )
        else:
            if activate_timer is not None:
                activate_timer.cancel()
                activate_timer = None
            if in_ambient and restore_timer is None and not restoring:
                restore_timer = _start_timer_locked(RESTORE_DELAY_SECS, restore_anc)

    if activate_now:
        _apply_ambient()


def _sync_worker(
    dirty: threading.Event, wake: threading.Event, stop: threading.Event
) -> None:
    while True:
        wake.wait()
        wake.clear()
        while dirty.is_set():
            dirty.clear()
            sync_state()
        if stop.is_set():
            return


def main() -> int:
    sync_state()

    proc = subprocess.Popen(
        ["pactl", "subscribe"],
        stdout=subprocess.PIPE,
        stderr=sys.stderr,
        text=True,
        bufsize=1,
    )
    assert proc.stdout is not None

    dirty = threading.Event()
    wake = threading.Event()
    stop = threading.Event()
    worker = threading.Thread(
        target=_sync_worker,
        args=(dirty, wake, stop),
        daemon=True,
    )
    worker.start()

    try:
        for line in proc.stdout:
            if "on source " in line:
                invalidate_sources_cache()
                dirty.set()
                wake.set()
            elif "on source-output" in line:
                dirty.set()
                wake.set()
    finally:
        stop.set()
        wake.set()
        worker.join(timeout=PACTL_TIMEOUT_SECS)

    return proc.wait()


if __name__ == "__main__":
    raise SystemExit(main())
