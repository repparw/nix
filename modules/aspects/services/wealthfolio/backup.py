from contextlib import closing
import json
import os
import shutil
import sqlite3
import stat
import tarfile
from pathlib import Path
from uuid import UUID

MAGIC = b"SQLite format 3\0"
src = Path(os.environ["WF_SRC"]).resolve(strict=True)
key = Path(os.environ["WF_KEY"])
stage = Path(os.environ["WF_STAGE"])
data_stage = stage / "data"
data_stage.mkdir(mode=0o700)


def open_regular_file(relative):
    path = src / relative
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise RuntimeError(f"non-regular file in Wealthfolio source: {path}")
        resolved = path.resolve(strict=True)
        try:
            rel_resolved = resolved.relative_to(src)
        except ValueError as exc:
            raise RuntimeError(
                f"path escapes Wealthfolio source directory: {path}"
            ) from exc
        if rel_resolved != relative:
            raise RuntimeError(f"path is not local to its archive location: {path}")
    except BaseException:
        os.close(fd)
        raise
    return fd, st


def read_regular_file(relative):
    fd, _ = open_regular_file(relative)
    with os.fdopen(fd, "rb") as fh:
        return fh.read()


def read_optional(relative):
    try:
        return read_regular_file(relative)
    except FileNotFoundError:
        return None


def copy_regular_file(relative, dst_file):
    fd, st = open_regular_file(relative)
    with os.fdopen(fd, "rb") as src_fh, dst_file.open("wb") as dst_fh:
        shutil.copyfileobj(src_fh, dst_fh)
    os.utime(dst_file, ns=(st.st_atime_ns, st.st_mtime_ns))
    os.chmod(dst_file, stat.S_IMODE(st.st_mode))


metadata = {
    Path("profiles.json"): read_regular_file(Path("profiles.json")),
    Path("secrets.json"): read_optional(Path("secrets.json")),
}
key_bytes = key.read_bytes()
if not key_bytes:
    raise RuntimeError("empty Wealthfolio encryption key")

registry = json.loads(metadata[Path("profiles.json")])
profiles = registry["profiles"]
ids = {str(UUID(profile["id"])) for profile in profiles}
default = registry["defaultProfileId"]
if (
    registry["version"] != 1
    or not ids
    or len(ids) != len(profiles)
    or default not in ids
):
    raise RuntimeError("invalid or empty Wealthfolio profile inventory")

expected = set()
for profile in profiles:
    profile_id = str(UUID(profile["id"]))
    legacy = profile.get("legacyDatabase")
    if legacy is not None:
        if profile_id != default:
            raise RuntimeError("legacy database belongs to a non-default profile")
        path = (src / legacy).resolve().relative_to(src)
    else:
        path = Path("profiles") / profile_id / "app.db"
    if path in expected or not (src / path).is_file():
        raise RuntimeError(
            "missing or shared database for a registered Wealthfolio profile"
        )
    expected.add(path)

snapshots = set()
for root, dirs, files in os.walk(src):
    rel_root = Path(root).relative_to(src)
    dirs[:] = [d for d in dirs if d not in ("scratch", "backups")]
    for d in dirs:
        dir_path = Path(root) / d
        if dir_path.is_symlink():
            raise RuntimeError(f"symlinked directory in Wealthfolio source: {dir_path}")
    (data_stage / rel_root).mkdir(parents=True, exist_ok=True)
    for name in files:
        if name.endswith(("-wal", "-shm", "-journal")):
            continue
        relative = rel_root / name
        if relative in metadata:
            continue
        src_file = Path(root) / name
        dst_file = data_stage / relative
        if relative in expected or name.endswith(".db"):
            fd, _ = open_regular_file(relative)
            with os.fdopen(fd, "rb") as fh:
                if fh.read(16) != MAGIC:
                    raise RuntimeError(
                        f"unsupported non-plaintext SQLite database (SQLCipher?): {src_file}"
                    )
            with closing(
                sqlite3.connect(f"file:{src_file}?mode=ro", uri=True, timeout=30)
            ) as conn:
                conn.execute("VACUUM INTO ?", (str(dst_file),))
            with closing(
                sqlite3.connect(f"file:{dst_file}?mode=ro&immutable=1", uri=True)
            ) as chk:
                if chk.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                    raise RuntimeError(f"SQLite quick_check failed: {dst_file}")
            snapshots.add(relative)
        else:
            copy_regular_file(relative, dst_file)

if not expected <= snapshots:
    raise RuntimeError("archive is missing a registered Wealthfolio database snapshot")

for relative, contents in metadata.items():
    if read_optional(relative) != contents:
        raise RuntimeError("Wealthfolio registry or vault changed during export")
    if contents is not None:
        (data_stage / relative).write_bytes(contents)

key_stage = stage / "secret-key"
if key.read_bytes() != key_bytes:
    raise RuntimeError("Wealthfolio encryption key changed during export")
key_stage.write_bytes(key_bytes)
os.chmod(key_stage, 0o400)

archive = stage / "wealthfolio.tar"
with tarfile.open(archive, "w") as tf:
    tf.add(data_stage, arcname="data")
    tf.add(key_stage, arcname="secret-key")
