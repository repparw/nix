"""Publish a private Pi services copy with transaction-consistent SQLite files."""

import json
from contextlib import closing
import os
from pathlib import Path
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile


EXCLUDED = {"dns/listener.conf", "dns/resolved.conf"}
SQLITE_HEADER = b"SQLite format 3\x00"


def secure_open(path, flags):
    """Pin each directory and reject links replaced after path validation."""
    descriptor = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
    try:
        for component in path.parts[1:-1]:
            child = os.open(
                component,
                os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                dir_fd=descriptor,
            )
            os.close(descriptor)
            descriptor = child
        opened = os.open(
            path.name, flags | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=descriptor
        )
        mode = os.fstat(opened).st_mode
        expected = stat.S_ISDIR if flags & os.O_DIRECTORY else stat.S_ISREG
        if not expected(mode):
            os.close(opened)
            raise ValueError(f"backup file type changed: {path.name}")
        return opened
    finally:
        os.close(descriptor)


def open_child(parent_fd, name, flags):
    """Open a direct child relative to a pinned directory descriptor."""
    opened = os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent_fd)
    mode = os.fstat(opened).st_mode
    expected = stat.S_ISDIR if flags & os.O_DIRECTORY else stat.S_ISREG
    if not expected(mode):
        os.close(opened)
        raise ValueError(f"backup file type changed: {name}")
    return opened


def is_sqlite(path):
    with os.fdopen(secure_open(path, os.O_RDONLY), "rb") as stream:
        return stream.read(16) == SQLITE_HEADER


def snapshot_database(source, destination):
    parent = secure_open(source.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        escaped_destination = str(destination).replace("'", "''")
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
                ".timeout 10000",
                f"./{source.name}",
                f"VACUUM INTO '{escaped_destination}';",
            ],
            cwd=f"/proc/self/fd/{parent}",
            pass_fds=(parent,),
            check=True,
            timeout=120,
        )
    finally:
        os.close(parent)
    with closing(
        sqlite3.connect(destination.as_uri() + "?mode=ro", uri=True)
    ) as snapshot:
        if snapshot.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
            raise ValueError(f"SQLite snapshot failed validation: {source.name}")


def validate_manifest(manifest_path):
    """Verify the staged Pi export manifest and every listed SQLite snapshot."""
    if not manifest_path.is_file() or not manifest_path.stat().st_size:
        raise ValueError(f"missing or empty export manifest: {manifest_path}")
    manifest = json.loads(manifest_path.read_text())
    if not isinstance(manifest, dict):
        raise ValueError(f"invalid export manifest: {manifest_path}")
    databases = manifest.get("sqlite")
    if not isinstance(databases, list) or not databases:
        raise ValueError(f"invalid export manifest sqlite list: {manifest_path}")
    base_dir = manifest_path.parent.resolve()
    for db_name in databases:
        if not isinstance(db_name, str) or not db_name:
            raise ValueError(f"invalid export manifest database path: {db_name!r}")
        db_rel = Path(db_name)
        if db_rel.is_absolute():
            raise ValueError(f"invalid export manifest database path: {db_name}")
        db_path = (base_dir / db_rel).resolve()
        if db_path == base_dir or not db_path.is_relative_to(base_dir):
            raise ValueError(f"invalid export manifest database path: {db_name}")
        if not db_path.is_file() or not db_path.stat().st_size:
            raise ValueError(f"export manifest database missing or empty: {db_name}")
    return manifest


def prepare(source, state, uid, gid):
    source = source.resolve(strict=True)
    if not (source / "hass/home-assistant_v2.db").is_file():
        raise ValueError("required Home Assistant database is missing")
    state.mkdir(mode=0o711, parents=True, exist_ok=True)
    temporary = Path(tempfile.mkdtemp(prefix="snapshot-", dir=state))
    pending = state / f".current-{temporary.name}"
    databases = []
    files = 0

    def resolve_link(path, relative):
        resolved = path.resolve(strict=True)
        if not (
            resolved.is_relative_to(source)
            or resolved.is_relative_to("/nix/store")
            or relative.as_posix() == "dns/hosts"
            and resolved == Path("/etc/hosts")
        ):
            raise ValueError(f"backup link escapes permitted source: {relative}")
        return resolved, resolved.stat()

    def copy(path, relative, ancestors, parent_fd):
        nonlocal files
        if relative.as_posix() in EXCLUDED:
            return
        entry = os.lstat(path.name, dir_fd=parent_fd)
        is_symlink = stat.S_ISLNK(entry.st_mode)
        if is_symlink:
            resolved, attributes = resolve_link(path, relative)
        else:
            resolved = path
            attributes = entry
        output = temporary / relative
        if stat.S_ISDIR(attributes.st_mode):
            if resolved in ancestors:
                raise ValueError(f"backup directory link cycle: {relative}")
            output.mkdir(mode=0o700)
            descriptor = (
                secure_open(resolved, os.O_RDONLY | os.O_DIRECTORY)
                if is_symlink
                else open_child(parent_fd, path.name, os.O_RDONLY | os.O_DIRECTORY)
            )
            try:
                for name in sorted(os.listdir(descriptor)):
                    copy(
                        resolved / name,
                        relative / name,
                        ancestors | {resolved},
                        descriptor,
                    )
            finally:
                os.close(descriptor)
        elif stat.S_ISREG(attributes.st_mode):
            for suffix in ("-wal", "-shm", "-journal"):
                if path.name.endswith(suffix):
                    base_name = path.name.removesuffix(suffix)
                    if not base_name:
                        break
                    base_relative = relative.with_name(base_name)
                    if base_relative.as_posix() in EXCLUDED:
                        break
                    try:
                        base_stat = os.lstat(base_name, dir_fd=parent_fd)
                    except FileNotFoundError:
                        base_stat = None
                    if base_stat is not None:
                        if stat.S_ISREG(base_stat.st_mode):
                            with os.fdopen(
                                open_child(parent_fd, base_name, os.O_RDONLY), "rb"
                            ) as base_stream:
                                if base_stream.read(16) == SQLITE_HEADER:
                                    return
                        elif stat.S_ISLNK(base_stat.st_mode):
                            base_resolved, base_attrs = resolve_link(
                                path.with_name(base_name), base_relative
                            )
                            if stat.S_ISREG(base_attrs.st_mode) and is_sqlite(
                                base_resolved
                            ):
                                return
                    break
            descriptor = (
                secure_open(resolved, os.O_RDONLY)
                if is_symlink
                else open_child(parent_fd, path.name, os.O_RDONLY)
            )
            with os.fdopen(descriptor, "rb") as reader:
                header = reader.read(16)
                is_database = header == SQLITE_HEADER
                if not is_database:
                    with output.open("wb") as writer:
                        if header:
                            writer.write(header)
                        shutil.copyfileobj(reader, writer)
            if is_database:
                snapshot_database(resolved, output)
                databases.append(relative.as_posix())
            if output.exists():
                os.chmod(output, 0o600 | (attributes.st_mode & 0o100))
            files += 1
        else:
            raise ValueError(f"unsupported backup file: {relative}")

    try:
        source_fd = secure_open(source, os.O_RDONLY | os.O_DIRECTORY)
        try:
            for name in sorted(os.listdir(source_fd)):
                copy(source / name, Path(name), {source}, source_fd)
        finally:
            os.close(source_fd)
        manifest = temporary / ".pi-services-export.json"
        manifest.write_text(
            json.dumps(dict(sqlite=databases, excluded=sorted(EXCLUDED))) + "\n"
        )
        os.chmod(manifest, 0o600)
        validate_manifest(manifest)
        for directory, directories, names in os.walk(temporary):
            for name in directories + names:
                os.chown(Path(directory) / name, uid, gid)
        os.chown(temporary, uid, gid)
        current = state / "current"
        previous = current.resolve() if current.is_symlink() else None
        pending.symlink_to(temporary.name)
        os.replace(pending, current)
    except BaseException:
        pending.unlink(missing_ok=True)
        shutil.rmtree(temporary)
        raise
    if (
        previous is not None
        and previous.parent == state
        and previous.name.startswith("snapshot-")
    ):
        shutil.rmtree(previous)
    print(
        f"prepared {files} files and {len(databases)} SQLite snapshots", file=sys.stderr
    )


if __name__ == "__main__":
    prepare(Path(sys.argv[1]), Path(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]))
