"""Stage service trees privately, with standalone SQLite snapshots."""

from contextlib import closing
import fcntl
import json
import os
from pathlib import Path
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile


EXCLUDED_DIRS = json.loads(
    Path(__file__).with_name("excluded-directories.json").read_text()
)
SIDECARS = ("-wal", "-shm", "-journal")
SQLITE_HEADER = b"SQLite format 3\x00"


def open_child(parent, name, flags):
    fd = os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    expected = stat.S_ISDIR if flags & os.O_DIRECTORY else stat.S_ISREG
    if not expected(os.fstat(fd).st_mode):
        os.close(fd)
        raise ValueError(f"backup file type changed: {name}")
    return fd


def secure_open(path, flags):
    if not path.is_absolute() or ".." in path.parts:
        raise ValueError(f"invalid backup path: {path}")
    parent = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
    try:
        for component in path.parts[1:-1]:
            child = open_child(parent, component, os.O_RDONLY | os.O_DIRECTORY)
            os.close(parent)
            parent = child
        return open_child(parent, path.name, flags)
    finally:
        os.close(parent)


def snapshot_database(parent, name, destination):
    # Keep SQLite on the pinned directory and reject a substituted symlink.
    escaped = str(destination).replace("'", "''")
    subprocess.run(
        [
            "sqlite3",
            "-readonly",
            "-nofollow",
            "-noinit",
            "-batch",
            "-cmd",
            ".timeout 30000",
            f"./{name}",
            f"VACUUM INTO '{escaped}';",
        ],
        cwd=f"/proc/self/fd/{parent}",
        pass_fds=(parent,),
        check=True,
        timeout=120,
    )
    if not destination.is_file() or not destination.stat().st_size:
        raise ValueError(f"missing or empty SQLite snapshot: {name}")
    with closing(
        sqlite3.connect(destination.as_uri() + "?mode=ro&immutable=1", uri=True)
    ) as snapshot:
        if snapshot.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
            raise ValueError(f"SQLite snapshot failed validation: {name}")


def reuse_file(previous, output, reader, attrs):
    # Both generations live under the root-only staging directory. Never link
    # the live source or update metadata on a shared inode.
    try:
        fd = secure_open(previous, os.O_RDONLY)
    except (OSError, ValueError):
        return False
    with os.fdopen(fd, "rb") as saved:
        old = os.fstat(fd)
        fields = ("st_size", "st_mtime_ns", "st_mode", "st_uid", "st_gid")
        if any(getattr(old, key) != getattr(attrs, key) for key in fields):
            return False
        offset = 0
        while chunk := saved.read(1024 * 1024):
            if os.pread(reader.fileno(), len(chunk), offset) != chunk:
                return False
            offset += len(chunk)
        if (
            offset != attrs.st_size
            or os.fstat(reader.fileno()).st_ctime_ns != attrs.st_ctime_ns
        ):
            return False
        os.link(previous, output, follow_symlinks=False)
        return True


def copy_tree(
    source, destination, *, required=(), exclude=(), strict=False, previous=None
):
    """Copy under a private staging root. Strict mode rejects links, special files and opaque .db files."""
    databases = set()

    def copy_directory(parent, relative):
        target = destination / relative
        target.mkdir(mode=0o700)
        # A database sorts before its sidecars. Never copy a live journal
        # beside a standalone snapshot or an alias to a database.
        skip_sidecars = set()
        for name in sorted(os.listdir(parent)):
            path = relative / name
            if path in exclude:
                continue
            if name in skip_sidecars:
                continue
            output = target / name
            attrs = os.stat(name, dir_fd=parent, follow_symlinks=False)
            if stat.S_ISDIR(attrs.st_mode):
                if not strict and name in EXCLUDED_DIRS:
                    continue
                child = open_child(parent, name, os.O_RDONLY | os.O_DIRECTORY)
                try:
                    copy_directory(child, path)
                finally:
                    os.close(child)
                continue
            if not strict and stat.S_ISLNK(attrs.st_mode):
                output.symlink_to(os.readlink(name, dir_fd=parent))
                os.chown(output, attrs.st_uid, attrs.st_gid, follow_symlinks=False)
                skip_sidecars.update(name + suffix for suffix in SIDECARS)
                continue
            if not strict and stat.S_ISSOCK(attrs.st_mode):
                continue
            if not stat.S_ISREG(attrs.st_mode):
                raise ValueError(f"unsupported backup file: {path}")
            with os.fdopen(open_child(parent, name, os.O_RDONLY), "rb") as reader:
                attrs = os.fstat(reader.fileno())
                header = reader.read(len(SQLITE_HEADER))
                if header == SQLITE_HEADER:
                    snapshot_database(parent, name, output)
                    databases.add(path)
                    skip_sidecars.update(name + suffix for suffix in SIDECARS)
                else:
                    if strict and name.endswith(".db"):
                        raise ValueError(
                            f"unsupported non-plaintext SQLite database: {path}"
                        )
                    if previous is not None and reuse_file(
                        previous / path, output, reader, attrs
                    ):
                        continue
                    with output.open("xb") as writer:
                        writer.write(header)
                        shutil.copyfileobj(reader, writer)
            copy_metadata(output, attrs)

        copy_metadata(target, os.fstat(parent))

    def copy_metadata(output, attrs):
        # The enclosing generation stays root-only even for shifted container UIDs.
        if not strict:
            os.chown(output, attrs.st_uid, attrs.st_gid)
        os.chmod(
            output, attrs.st_mode & (0o3777 if stat.S_ISDIR(attrs.st_mode) else 0o777)
        )
        os.utime(output, ns=(attrs.st_atime_ns, attrs.st_mtime_ns))

    root = secure_open(source, os.O_RDONLY | os.O_DIRECTORY)
    try:
        copy_directory(root, Path())
    finally:
        os.close(root)
    missing = set(map(Path, required)) - databases
    if missing:
        raise ValueError(f"missing required SQLite snapshots: {sorted(missing)}")
    return sorted(databases)


def reclaim_incomplete(state, active):
    state_resolved = state.resolve()
    for entry in state.iterdir():
        if entry.name.startswith(".current-") and entry.is_symlink():
            entry.unlink(missing_ok=True)
            continue
        if (
            not entry.name.startswith("snapshot-")
            or entry.is_symlink()
            or not entry.is_dir()
        ):
            continue
        resolved = entry.resolve()
        if resolved.parent != state_resolved or (
            active is not None and resolved == active
        ):
            continue
        manifest = entry / "manifest.json"
        if (
            manifest.is_file()
            and not manifest.is_symlink()
            and manifest.stat().st_size > 0
        ):
            continue
        shutil.rmtree(entry)


def prepare(source, state, required):
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock_fd = os.open(state, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        state_resolved = state.resolve()
        current = state / "current"
        previous = current.resolve() if current.is_symlink() else None
        if previous and (
            previous.parent != state_resolved
            or not previous.name.startswith("snapshot-")
        ):
            raise ValueError("invalid service generation")
        reclaim_incomplete(state, previous)
        temporary = Path(tempfile.mkdtemp(prefix="snapshot-", dir=state))
        pending = state / f".current-{temporary.name}"
        try:
            databases = copy_tree(
                source,
                temporary / "services",
                required=required,
                previous=previous / "services"
                if previous is not None and previous.exists()
                else None,
            )
            if not databases:
                raise ValueError("no SQLite databases in service export")
            manifest = temporary / "manifest.json"
            manifest_tmp = temporary / ".manifest.json.tmp"
            manifest_tmp.write_text(
                json.dumps({"sqlite": [f"services/{db}" for db in databases]}) + "\n"
            )
            os.replace(manifest_tmp, manifest)
            pending.symlink_to(temporary.name)
            os.replace(pending, current)
        except BaseException:
            pending.unlink(missing_ok=True)
            shutil.rmtree(temporary)
            raise
        if previous is not None and previous.exists():
            shutil.rmtree(previous)
        print(f"prepared {len(databases)} SQLite snapshots", file=sys.stderr)
    finally:
        os.close(lock_fd)


if __name__ == "__main__":
    prepare(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3:])
