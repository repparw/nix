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

state_lock = threading.Lock()
in_ambient = False
activate_timer: threading.Timer | None = None
restore_timer: threading.Timer | None = None


def pactl_json(*args: str) -> list[dict]:
    out = subprocess.check_output(["pactl", "-f", "json", *args], text=True)
    return json.loads(out)


def is_ignored_app(props: dict) -> bool:
    if not IGNORE_APPS:
        return False
    app_name = str(props.get("application.name", "")).lower()
    binary = str(props.get("application.process.binary", "")).lower()
    return any(tok in app_name or tok in binary for tok in IGNORE_APPS)


def is_mic_active() -> bool:
    try:
        sources = {s["index"]: s["name"] for s in pactl_json("list", "sources")}
        outputs = pactl_json("list", "source-outputs")
    except (subprocess.CalledProcessError, json.JSONDecodeError, KeyError) as exc:
        print(f"pactl query failed: {exc}", file=sys.stderr, flush=True)
        return False

    for stream in outputs:
        if stream.get("corked", False):
            continue

        props = stream.get("properties", {})
        if props.get("media.name") == "Peak detect":
            continue
        if is_ignored_app(props):
            continue

        src_name = sources.get(stream.get("source"), "")
        if not src_name or src_name.endswith(".monitor"):
            continue

        if MIC_SOURCE:
            if MIC_SOURCE in src_name:
                return True
        elif not src_name.startswith("bluez_input."):
            return True

    return False


def run_sonyctl(cmd: list[str]) -> bool:
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        msg = (res.stderr or res.stdout).strip()
        print(
            f"command {cmd} failed ({res.returncode}): {msg}",
            file=sys.stderr,
            flush=True,
        )
        return False
    return True


def enter_ambient() -> None:
    global in_ambient, activate_timer
    with state_lock:
        activate_timer = None
        if in_ambient or not is_mic_active():
            return
        if run_sonyctl(CMD_AMBIENT):
            in_ambient = True
            print(f"mic active -> Ambient ({AMBIENT_LEVEL})", flush=True)


def restore_anc() -> None:
    global in_ambient, restore_timer
    with state_lock:
        restore_timer = None
        if not in_ambient or is_mic_active():
            return
        if run_sonyctl(CMD_ANC):
            in_ambient = False
            print("mic idle -> ANC on", flush=True)


def sync_state() -> None:
    global activate_timer, restore_timer
    active = is_mic_active()

    with state_lock:
        if active:
            if restore_timer is not None:
                restore_timer.cancel()
                restore_timer = None
            if not in_ambient and activate_timer is None:
                if ACTIVATE_DELAY_SECS <= 0:
                    if run_sonyctl(CMD_AMBIENT):
                        in_ambient_set()
                else:
                    activate_timer = threading.Timer(ACTIVATE_DELAY_SECS, enter_ambient)
                    activate_timer.daemon = True
                    activate_timer.start()
        else:
            if activate_timer is not None:
                activate_timer.cancel()
                activate_timer = None
            if in_ambient and restore_timer is None:
                restore_timer = threading.Timer(RESTORE_DELAY_SECS, restore_anc)
                restore_timer.daemon = True
                restore_timer.start()


def in_ambient_set() -> None:
    global in_ambient
    in_ambient = True
    print(f"mic active -> Ambient ({AMBIENT_LEVEL})", flush=True)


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

    for line in proc.stdout:
        if "on source-output" in line:
            sync_state()

    return proc.wait()


if __name__ == "__main__":
    raise SystemExit(main())
