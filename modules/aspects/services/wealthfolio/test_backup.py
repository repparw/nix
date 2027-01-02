import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path
from uuid import UUID

exporter = Path(sys.argv[1]).resolve()
os.umask(0o077)


def create_database(path, marker):
    path.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(path)
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("CREATE TABLE fixture (marker INTEGER)")
    db.execute("INSERT INTO fixture VALUES (?)", (marker,))
    db.commit()
    return db


def build_fixture(root, *, include_secrets=True, populate=True):
    src = root / "installation"
    src.mkdir()
    key = root / "key"
    key.write_bytes(b"fixture-only key")
    profiles = [{"id": str(UUID(int=i)), "legacyDatabase": None} for i in range(1, 4)]
    # Exercise an adopted default alongside separately stored profiles.
    legacy = src / "wealthfolio.db"
    profiles[0]["legacyDatabase"] = str(legacy)
    registry = {
        "version": 1,
        "defaultProfileId": profiles[0]["id"],
        "profiles": profiles,
    }
    (src / "profiles.json").write_text(json.dumps(registry))
    if include_secrets:
        (src / "secrets.json").write_bytes(b"fixture-only opaque vault")
    databases = [legacy] + [src / "profiles" / p["id"] / "app.db" for p in profiles[1:]]
    if populate:
        for i, path in enumerate(databases):
            create_database(path, i).close()
    return src, key, registry, databases


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    src, key, registry, databases = build_fixture(root, populate=False)
    vault = src / "secrets.json"
    stage = root / "stage"
    env = dict(os.environ, WF_SRC=str(src), WF_KEY=str(key), WF_STAGE=str(stage))
    with create_database(databases[0], 0) as first:
        stage.mkdir()
        result = subprocess.run(
            [sys.executable, exporter], env=env, capture_output=True
        )
        assert result.returncode != 0
        assert b"missing or shared database" in result.stderr
        assert not (stage / "wealthfolio.tar").exists()

        others = [create_database(path, i) for i, path in enumerate(databases[1:], 1)]
        try:
            subprocess.run([sys.executable, exporter], env=env, check=True)
        finally:
            for db in others:
                db.close()
        archive = stage / "wealthfolio.tar"
        assert archive.stat().st_mode & 0o777 == 0o600
        restore = root / "restore"
        restore.mkdir()
        with tarfile.open(archive) as tar:
            assert not any(
                n.endswith(("-wal", "-shm", "-journal")) for n in tar.getnames()
            )
            assert tar.getmember("secret-key").mode == 0o400
            tar.extractall(restore, filter="data")
        assert (restore / "secret-key").read_bytes() == key.read_bytes()
        assert (restore / "secret-key").stat().st_mode & 0o077 == 0
        assert json.loads((restore / "data/profiles.json").read_bytes()) == registry
        assert (restore / "data/secrets.json").read_bytes() == vault.read_bytes()
        for i, path in enumerate(databases):
            restored = restore / "data" / path.relative_to(src)
            with sqlite3.connect(f"{restored.as_uri()}?immutable=1", uri=True) as db:
                assert db.execute("PRAGMA integrity_check").fetchall() == [("ok",)]
                assert db.execute("SELECT marker FROM fixture").fetchall() == [(i,)]
    first.close()


# Verify optional secrets.json absence, regular extra files, and skipped scratch/backups dirs.
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    src, key, registry, _ = build_fixture(root, include_secrets=False)
    extra = src / "extra.txt"
    extra.write_bytes(b"regular extra payload")
    os.chmod(extra, 0o640)
    (src / "scratch").mkdir()
    (src / "scratch" / "ignored.txt").write_bytes(b"ignore me")
    (src / "backups").mkdir()
    (src / "backups" / "ignored.txt").write_bytes(b"ignore me too")
    stage = root / "stage"
    stage.mkdir()
    env = dict(os.environ, WF_SRC=str(src), WF_KEY=str(key), WF_STAGE=str(stage))
    subprocess.run([sys.executable, exporter], env=env, check=True, timeout=10)
    archive = stage / "wealthfolio.tar"
    with tarfile.open(archive) as tar:
        names = set(tar.getnames())
        assert "data/secrets.json" not in names
        assert "data/extra.txt" in names
        assert not any(n.startswith(("data/scratch", "data/backups")) for n in names)
        assert tar.extractfile("data/extra.txt").read() == b"regular extra payload"
        assert tar.getmember("data/extra.txt").mode == 0o640


def assert_rejected(mutate):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        src, key, _, databases = build_fixture(root)
        canary = root / "canary.txt"
        canary.write_bytes(b"outside-secret")
        external_dir = root / "external-dir"
        external_dir.mkdir()
        (external_dir / "leak.txt").write_bytes(b"outside-dir-secret")
        mutate(src, canary, external_dir, databases)
        stage = root / "stage"
        stage.mkdir()
        env = dict(os.environ, WF_SRC=str(src), WF_KEY=str(key), WF_STAGE=str(stage))
        result = subprocess.run(
            [sys.executable, exporter],
            env=env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        assert result.returncode != 0, f"expected failure, got 0: {result.stdout}"
        assert not (stage / "wealthfolio.tar").exists()


def replace_with_symlink(target, link_dest):
    if target.exists() or target.is_symlink():
        target.unlink()
    os.symlink(link_dest, target)


def replace_with_fifo(target):
    if target.exists() or target.is_symlink():
        target.unlink()
    os.mkfifo(target)


assert_rejected(lambda src, _c, _d, _dbs: (src.parent / "key").write_bytes(b""))
assert_rejected(lambda src, _c, _d, _dbs: (src.parent / "key").unlink())

# profiles.json symlink and FIFO
assert_rejected(
    lambda src, canary, _d, _dbs: replace_with_symlink(src / "profiles.json", canary)
)
assert_rejected(lambda src, _c, _d, _dbs: replace_with_fifo(src / "profiles.json"))

# secrets.json symlink (valid and dangling) and FIFO
assert_rejected(
    lambda src, canary, _d, _dbs: replace_with_symlink(src / "secrets.json", canary)
)
assert_rejected(
    lambda src, canary, _d, _dbs: replace_with_symlink(
        src / "secrets.json", canary.with_name("missing-target")
    )
)
assert_rejected(lambda src, _c, _d, _dbs: replace_with_fifo(src / "secrets.json"))

# Non-database file symlink and FIFO
assert_rejected(
    lambda src, canary, _d, _dbs: replace_with_symlink(src / "extra.txt", canary)
)
assert_rejected(lambda src, _c, _d, _dbs: replace_with_fifo(src / "extra.fifo"))

# Symlinked directory inside WF_SRC
assert_rejected(lambda src, _c, ext_dir, _dbs: os.symlink(ext_dir, src / "linked-dir"))

# Symlinked and FIFO .db files
assert_rejected(
    lambda src, canary, _d, _dbs: replace_with_symlink(src / "extra.db", canary)
)
assert_rejected(lambda src, _c, _d, _dbs: replace_with_fifo(src / "extra.db"))
assert_rejected(lambda _src, canary, _d, dbs: replace_with_symlink(dbs[1], canary))
assert_rejected(lambda _src, _c, _d, dbs: replace_with_fifo(dbs[1]))


def redirect_profile(src, canary, external, databases):
    create_database(external / "app.db", 99).close()
    profile = databases[1].parent
    databases[1].unlink()
    profile.rmdir()
    profile.symlink_to(external)


assert_rejected(redirect_profile)


# Simulated TOCTOU swap: even if a .db file is replaced with a symlink to a valid
# external SQLite database right after the header check, sqlite3 -nofollow rejects it.
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    src, key, _, _ = build_fixture(root)
    external_db = root / "external.db"
    create_database(external_db, 42).close()
    real_sqlite3 = shutil.which("sqlite3")
    assert real_sqlite3 is not None
    shim_dir = root / "bin"
    shim_dir.mkdir()
    shim = shim_dir / "sqlite3"
    shim.write_text(
        f"#!{sys.executable}\n"
        "import os, sys\n"
        'assert "-nofollow" in sys.argv, sys.argv\n'
        'assert "-readonly" in sys.argv, sys.argv\n'
        "target = os.environ['SWAP_TARGET']\n"
        "external = os.environ['EXTERNAL_DB']\n"
        "if sys.argv[-2] == './' + os.path.basename(target) and not os.path.islink(target):\n"
        "    os.unlink(target)\n"
        "    os.symlink(external, target)\n"
        f"os.execv({real_sqlite3!r}, [{real_sqlite3!r}, *sys.argv[1:]])\n"
    )
    os.chmod(shim, 0o700)
    stage = root / "stage"
    stage.mkdir()
    env = dict(
        os.environ,
        PATH=f"{shim_dir}:{os.environ['PATH']}",
        WF_SRC=str(src),
        WF_KEY=str(key),
        WF_STAGE=str(stage),
        SWAP_TARGET=str(src / "wealthfolio.db"),
        EXTERNAL_DB=str(external_db),
    )
    result = subprocess.run(
        [sys.executable, exporter],
        env=env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert result.returncode != 0, f"expected -nofollow failure, got 0: {result.stdout}"
    assert "unable to open database" in result.stderr, result.stderr
    assert not (stage / "wealthfolio.tar").exists()
