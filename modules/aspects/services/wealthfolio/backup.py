from contextlib import closing
import json
import os
import shutil
import sqlite3
import stat
import subprocess
import tarfile
from pathlib import Path
from uuid import UUID

MAGIC = b"SQLite format 3\0"
src = Path(os.environ["WF_SRC"]).resolve(strict=True)
key = Path(os.environ["WF_KEY"])
stage = Path(os.environ["WF_STAGE"]).resolve()
data_stage = stage / "data"
data_stage.mkdir(mode=0o700)


def open_relative_dir(relative_dir):
    """Pin each directory under WF_SRC without following symlinks."""
    if relative_dir.is_absolute():
        raise RuntimeError(f"path escapes Wealthfolio source directory: {relative_dir}")
    descriptor = os.open(src, os.O_RDONLY | os.O_DIRECTORY)
    try:
        for component in relative_dir.parts:
            if component in ("", "."):
                continue
            if component == "..":
                raise RuntimeError(
                    f"path escapes Wealthfolio source directory: {relative_dir}"
                )
            child = os.open(
                component,
                os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                dir_fd=descriptor,
            )
            os.close(descriptor)
            descriptor = child
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def open_regular_file(relative):
    if relative.is_absolute() or not relative.name or relative.name in (".", ".."):
        raise RuntimeError(f"invalid relative path in Wealthfolio source: {relative}")
    parent = open_relative_dir(relative.parent)
    try:
        fd = os.open(
            relative.name,
            os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
            dir_fd=parent,
        )
    finally:
        os.close(parent)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise RuntimeError(
                f"non-regular file in Wealthfolio source: {src / relative}"
            )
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


def snapshot_database(relative, dst_file):
    if relative.is_absolute() or not relative.name or relative.name in (".", ".."):
        raise RuntimeError(f"invalid relative path in Wealthfolio source: {relative}")
    parent = open_relative_dir(relative.parent)
    try:
        fd = os.open(
            relative.name,
            os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
            dir_fd=parent,
        )
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode):
                raise RuntimeError(
                    f"non-regular file in Wealthfolio source: {src / relative}"
                )
        except BaseException:
            os.close(fd)
            raise
        with os.fdopen(fd, "rb") as fh:
            if fh.read(16) != MAGIC:
                raise RuntimeError(
                    f"unsupported non-plaintext SQLite database (SQLCipher?): {src / relative}"
                )
        escaped_dst = str(dst_file).replace("'", "''")
        # A pinned directory plus SQLite's NOFOLLOW flag prevents the database
        # being swapped for a privileged external symlink between checks.
        subprocess.run(
            [
                "sqlite3",
                "-readonly",
                "-nofollow",
                "-noinit",
                "-batch",
                "-cmd",
                ".timeout 30000",
                f"./{relative.name}",
                f"VACUUM INTO '{escaped_dst}';",
            ],
            cwd=f"/proc/self/fd/{parent}",
            pass_fds=(parent,),
            check=True,
            timeout=120,
        )
    finally:
        os.close(parent)
    with closing(
        sqlite3.connect(dst_file.as_uri() + "?mode=ro&immutable=1", uri=True)
    ) as chk:
        if chk.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
            raise RuntimeError(f"SQLite quick_check failed: {dst_file}")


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
        dst_file = data_stage / relative
        if relative in expected or name.endswith(".db"):
            snapshot_database(relative, dst_file)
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
