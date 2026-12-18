import configparser
import fcntl
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
from unittest.mock import patch


helper = runpy.run_path(sys.argv[1])
with tempfile.TemporaryDirectory() as root:
    base = Path(root)
    seed = base / "run" / "seed"
    seed.parent.mkdir()
    directory = base / "persist" / "state"
    directory.parent.mkdir()
    state = directory / "rclone.conf"
    original = """[gdrive]
type = drive
scope = drive
client_id = fixture
client_secret = old
token = {"refresh_token":"initial","access_token":"short"}
[gd-crypt]
type = crypt
remote = gdrive:fixture
password = fake%value
[claro]
type = webdav
"""
    seed.write_text(original)
    launch = [
        sys.executable,
        "-c",
        "import runpy,sys,pathlib; runpy.run_path(sys.argv[1])['run']("
        "pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3]), sys.argv[4:])",
        sys.argv[1],
        str(seed),
        str(directory),
        sys.executable,
        "-c",
    ]
    fake = """
import os, pathlib, sys
p = pathlib.Path(os.environ["RCLONE_CONFIG"])
assert "initial" in p.read_text()
print("ready", flush=True)
sys.stdin.readline()
p.write_text(p.read_text().replace("initial", "rotated"))
"""
    with subprocess.Popen(
        launch + [fake], stdin=subprocess.PIPE, stdout=subprocess.PIPE
    ) as first:
        assert first.stdout.readline() == b"ready\n"
        assert directory.stat().st_mode & 0o777 == 0o700
        assert state.stat().st_mode & 0o777 == 0o600
        assert "claro" not in state.read_text()
        fd = os.open(directory, os.O_DIRECTORY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            raise AssertionError("lock lost across exec")
        except BlockingIOError:
            pass
        finally:
            os.close(fd)
        first.communicate(b"go\n", timeout=5)
        assert first.returncode == 0
    assert seed.read_text() == original
    for version in [
        original.replace("old", "new")
        .replace("initial", "replacement")
        .replace("scope = drive", "scope = changed"),
        original,
    ]:
        seed.unlink()
        seed.parent.rmdir()
        seed.parent.mkdir()
        seed.write_text(version)
        check = """
import os, sys
assert os.environ["RCLONE_CONFIG_GDRIVE_CLIENT_SECRET"] == sys.argv[1]
assert os.environ["RCLONE_CONFIG_GD-CRYPT_PASSWORD"] == "fake%value"
"""
        expected = helper["read_config"](seed)["gdrive"]["client_secret"]
        subprocess.run(launch + [check, expected], check=True, timeout=5)
        result = helper["read_config"](state)
        assert json.loads(result["gdrive"]["token"])["refresh_token"] == "rotated"
        assert (
            result["gdrive"]["scope"] == helper["read_config"](seed)["gdrive"]["scope"]
        )
        assert "client_secret" not in result["gdrive"]
        assert "password" not in result["gd-crypt"]

    def rejects():
        try:
            helper["prepare"](seed, directory, -1)
        except (ValueError, configparser.Error, OSError):
            return
        raise AssertionError("unsafe bootstrap")

    saved = state.read_bytes()
    seed.write_text(original.replace("fixture", "different"))
    rejects()
    assert state.read_bytes() == saved
    seed.write_text(original.replace("scope = drive", "scope = changed"))
    with patch("os.replace", side_effect=OSError):
        rejects()
    assert state.read_bytes() == saved and list(directory.iterdir()) == [state]
    state.write_text("broken")
    rejects()
    assert state.read_text() == "broken"
    state.rename(directory / "rclone.conf.old123")
    rejects()
    assert not state.exists()
    state.symlink_to(seed)
    rejects()
    assert state.is_symlink()

    # Exercise the pinned crypt backend with a local directory and no network.
    rclone = sys.argv[2]
    password = (
        subprocess.check_output(
            [rclone, "obscure", "-"], input=b"fixture", env={"HOME": root}
        )
        .decode()
        .strip()
    )
    seed.write_text(
        original.replace("fake%value", password).replace("gdrive:fixture", root)
    )
    subprocess.run(
        launch[:4]
        + [
            str(seed),
            str(base / "offline"),
            rclone,
            "cryptdecode",
            "--reverse",
            "gd-crypt:",
            "fixture",
        ],
        env={"HOME": root},
        check=True,
        stdout=subprocess.DEVNULL,
        timeout=10,
    )
