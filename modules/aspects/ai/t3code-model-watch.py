import subprocess
import sys
import time
from pathlib import Path

from inotify_simple import INotify, flags

base = Path.home() / ".t3"
settings = base / "userdata/settings.json"
separator = sys.argv.index("--")
catalogs = set(sys.argv[1:separator])
command = sys.argv[separator + 1 :]
base.mkdir(mode=0o700, exist_ok=True)
changes = flags.MOVED_TO | flags.MOVED_FROM | flags.DELETE

while True:
    # Watch the parent first so a missing or replaced directory can recover.
    # Re-arm before reading the catalogs so writes during publication queue up.
    with INotify() as events:
        ready = settings.exists()
        directory, names = (
            ("caches", catalogs) if ready else ("userdata", {"settings.json"})
        )
        parent = events.add_watch(base, changes | flags.CREATE)
        try:
            events.add_watch(base / directory, changes | flags.CLOSE_WRITE)
        except FileNotFoundError:
            pass  # The parent watch will see it appear.

        if ready:
            subprocess.run(command, check=False)
        if ready != settings.exists():
            continue  # Settings changed while installing watches or reconciling.

        while not any(
            event.mask & flags.Q_OVERFLOW
            or (event.name == directory if event.wd == parent else event.name in names)
            for event in events.read()
        ):
            pass
    # A fixed window bounds the delay even under continuous probe writes.
    time.sleep(0.25)
