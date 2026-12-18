import configparser
import fcntl
import json
import os
from pathlib import Path
import stat
import sys
import tempfile


def read_config(path):
    config = configparser.ConfigParser(interpolation=None, delimiters=("=",))
    with path.open() as source:
        config.read_file(source)
    drive = config["gdrive"]
    token = json.loads(drive["token"])
    refresh = token.get("refresh_token")
    if not drive["client_id"] or not isinstance(refresh, str) or not refresh:
        raise ValueError
    return config


def prepare(seed, directory, lock):
    path = directory / "rclone.conf"
    source = read_config(seed)
    config = configparser.ConfigParser(interpolation=None)
    config["gdrive"] = {
        k: source["gdrive"][k] for k in ("type", "scope", "client_id", "token")
    }
    config["gd-crypt"] = {k: source["gd-crypt"][k] for k in ("type", "remote")}
    # Only the rclone child needs these static settings. Keep them off disk.
    os.environ["RCLONE_CONFIG_GDRIVE_CLIENT_SECRET"] = source["gdrive"]["client_secret"]
    os.environ["RCLONE_CONFIG_GD-CRYPT_PASSWORD"] = source["gd-crypt"]["password"]
    try:
        info = path.lstat()
    except FileNotFoundError:
        # A crash between rclone's two renames can leave only its backup.
        if any(directory.glob("rclone.conf*")):
            raise ValueError
    else:
        if (
            info.st_uid != os.geteuid()
            or info.st_mode != (stat.S_IFREG | 0o600)
            or info.st_nlink != 1
        ):
            raise ValueError
        current = read_config(path)
        if current["gdrive"]["client_id"] != config["gdrive"]["client_id"]:
            raise ValueError
        config["gdrive"]["token"] = current["gdrive"]["token"]
        if current == config:
            return path

    with tempfile.NamedTemporaryFile(mode="w", dir=directory, delete=False) as tmp:
        try:
            config.write(tmp)
            tmp.flush()
            os.fsync(tmp.fileno())
            os.replace(tmp.name, path)
            os.fsync(lock)
        finally:
            Path(tmp.name).unlink(missing_ok=True)
    return path


def run(seed, directory, command):
    os.umask(0o077)
    directory.mkdir(mode=0o700, exist_ok=True)
    lock = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
    info = os.fstat(lock)
    if info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise ValueError
    # Lock the directory because rclone replaces the config inode on refresh.
    fcntl.flock(lock, fcntl.LOCK_EX)
    os.environ["RCLONE_CONFIG"] = str(prepare(seed, directory, lock))
    os.set_inheritable(lock, True)
    os.execv(command[0], command)


if __name__ == "__main__":
    try:
        if os.geteuid() != 0 or not os.path.ismount("/persist"):
            raise ValueError
        run(Path(sys.argv[1]), Path("/persist/restic-rclone"), sys.argv[2:])
    except Exception:
        sys.exit(
            "Cannot prepare private Drive state. Check /persist, permissions and OAuth client identity."
        )
