"""Snapshot live SQLite databases. Only Wealthfolio needs a standalone tree."""

from contextlib import closing
import json
import os
import re
from pathlib import Path
import shutil
import sqlite3
import stat
import subprocess
import sys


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


def copy_tree(source, destination, *, required=(), exclude=(), live_excludes=None):
    strict = live_excludes is None
    databases = set()

    def copy_directory(parent, relative):
        target = destination / relative
        if strict:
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
            try:
                attrs = os.stat(name, dir_fd=parent, follow_symlinks=False)
                if stat.S_ISDIR(attrs.st_mode):
                    if not strict and name in EXCLUDED_DIRS:
                        continue
                    child = open_child(parent, name, os.O_RDONLY | os.O_DIRECTORY)
                elif stat.S_ISREG(attrs.st_mode):
                    child = open_child(parent, name, os.O_RDONLY)
            except FileNotFoundError:
                if strict:
                    raise
                # A disappearing temporary file must not drop the whole service tree.
                # Required databases are checked after the scan.
                live_excludes.append(path)
                continue
            if stat.S_ISDIR(attrs.st_mode):
                try:
                    copy_directory(child, path)
                finally:
                    os.close(child)
                continue
            if not strict and stat.S_ISLNK(attrs.st_mode):
                live_excludes.extend(
                    path.with_name(name + suffix) for suffix in SIDECARS
                )
                skip_sidecars.update(name + suffix for suffix in SIDECARS)
                continue
            if not strict and stat.S_ISSOCK(attrs.st_mode):
                continue
            if not stat.S_ISREG(attrs.st_mode):
                raise ValueError(f"unsupported backup file: {path}")
            with os.fdopen(child, "rb") as reader:
                attrs = os.fstat(reader.fileno())
                header = reader.read(len(SQLITE_HEADER))
                if header == SQLITE_HEADER:
                    if not strict:
                        target.mkdir(parents=True, exist_ok=True, mode=0o700)
                        live_excludes.append(path)
                        live_excludes.extend(
                            path.with_name(name + suffix) for suffix in SIDECARS
                        )
                    snapshot_database(parent, name, output)
                    databases.add(path)
                    skip_sidecars.update(name + suffix for suffix in SIDECARS)
                elif strict:
                    if name.endswith(".db"):
                        raise ValueError(
                            f"unsupported non-plaintext SQLite database: {path}"
                        )
                    with output.open("xb") as writer:
                        writer.write(header)
                        shutil.copyfileobj(reader, writer)
                else:
                    continue
            copy_metadata(output, attrs)

        if strict:
            copy_metadata(target, os.fstat(parent))

    def copy_metadata(output, attrs):
        # The job runtime directory stays root-only even for shifted container UIDs.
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


def prepare(source, runtime, required):
    # Restic also uploads unaffected sources after a failed export. Publish the
    # two roots only after every SQLite snapshot and its exclusions are ready.
    include = runtime / "services.include"
    exclude = runtime / "services.exclude"
    include.write_bytes(b"")
    exclude.write_bytes(b"")
    snapshots = runtime / "services"
    snapshots.mkdir(mode=0o700)
    ignored = []
    databases = copy_tree(source, snapshots, required=required, live_excludes=ignored)
    if not databases:
        raise ValueError("no SQLite databases in service export")
    with exclude.open("w") as file:
        for relative in ignored:
            # Restic expands environment variables and treats lines as globs.
            path = str(source / relative)
            if path != path.rstrip() or "\r" in path or "\n" in path:
                raise ValueError("unsafe Restic exclusion path")
            literal = re.sub(r"([\\*?\[\]])", r"\\\1", path.replace("$", "$$"))
            print(literal, file=file)
    pending = runtime / "services.pending"
    pending.write_text(f"{source}\n{snapshots}\n")
    os.replace(pending, include)


def verify(source, runtime, listing):
    # A live rescan misses databases removed between upload and promotion.
    def sizes(directory):
        return {
            path: path.stat().st_size for path in directory.rglob("*") if path.is_file()
        }

    missing = sizes(runtime / "services")
    if not missing:
        raise ValueError("no staged SQLite databases")
    missing.update(sizes(runtime / "home"))
    for node in map(json.loads, listing):
        if node.get("type") != "file":
            continue
        path = Path(node["path"])
        if missing.get(path) == node.get("size", 0):
            del missing[path]
        elif path.is_relative_to(source):
            with os.fdopen(secure_open(path, os.O_RDONLY), "rb") as file:
                if os.fstat(file.fileno()).st_ino != node["inode"]:
                    raise ValueError(f"replaced during backup: {path}")
                if file.read(len(SQLITE_HEADER)) == SQLITE_HEADER:
                    raise ValueError(f"unstaged SQLite database: {path}")
    if missing:
        raise ValueError(
            f"missing archived SQLite databases or size mismatch: {sorted(missing)}"
        )


if __name__ == "__main__":
    runtime = Path(os.environ["RUNTIME_DIRECTORY"])
    if sys.argv[2:] == ["--verify"]:
        verify(Path(sys.argv[1]), runtime, sys.stdin)
    else:
        prepare(Path(sys.argv[1]), runtime, sys.argv[2:])
