import configparser
import fcntl
import hashlib
import json
import os
from pathlib import Path
import stat
import sys


def prepare(directory):
    os.umask(0o077)
    directory.mkdir(mode=0o700, exist_ok=True)
    lock = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
    info = os.fstat(lock)
    if info.st_uid != os.geteuid() or info.st_mode & 0o077:
        raise ValueError
    # rclone replaces the config on refresh. Hold the directory lock through exec.
    fcntl.flock(lock, fcntl.LOCK_EX)
    os.set_inheritable(lock, True)

    seed = configparser.ConfigParser(interpolation=None)
    with open(os.environ["RCLONE_CONFIG"]) as source:
        seed.read_file(source)
    token = seed["gdrive"].pop("token")
    client = seed["gdrive"]["client_id"]
    refresh = json.loads(token)["refresh_token"]
    if not client or not refresh:
        raise ValueError
    for remote in ("gdrive", "gd-crypt"):
        for key, value in seed[remote].items():
            os.environ[f"RCLONE_CONFIG_{remote}_{key}".upper()] = value

    # A replacement grant starts fresh. Access-token expiry and activation do not.
    grant = hashlib.sha256((client + "\0" + refresh).encode()).hexdigest()
    path = directory / f"{grant}.conf"
    if path.exists():
        info = path.lstat()
        if info.st_uid != os.geteuid() or info.st_mode != stat.S_IFREG | 0o600:
            raise ValueError
    else:
        if any(directory.glob(f"{path.name}*")):
            raise ValueError  # Interrupted rclone save. Preserve the previous token.
        pending = path.with_suffix(".conf.new")
        with pending.open("x") as config:
            config.write(f"[gdrive]\ntype = drive\ntoken = {token}\n")
        pending.replace(path)
    os.environ["RCLONE_CONFIG"] = str(path)


if __name__ == "__main__":
    try:
        if os.geteuid() != 0 or not os.path.ismount("/persist"):
            raise ValueError
        prepare(Path("/persist/restic-rclone"))
    except (OSError, ValueError, KeyError, TypeError, configparser.Error):
        sys.exit("Check the Drive seed and /persist/restic-rclone permissions.")
    os.execv(sys.argv[1], sys.argv[1:])
