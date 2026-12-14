import json
import os
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path
from uuid import UUID

exporter = Path(sys.argv[1]).resolve()
os.umask(0o077)

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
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
    registry_file = src / "profiles.json"
    registry_file.write_text(json.dumps(registry))
    vault = src / "secrets.json"
    vault.write_bytes(b"fixture-only opaque vault")
    stage = root / "stage"
    env = dict(os.environ, WF_SRC=str(src), WF_KEY=str(key), WF_STAGE=str(stage))
    databases = [legacy] + [src / "profiles" / p["id"] / "app.db" for p in profiles[1:]]

    def create_database(path, marker):
        path.parent.mkdir(parents=True, exist_ok=True)
        db = sqlite3.connect(path)
        db.execute("PRAGMA journal_mode=WAL")
        db.execute("CREATE TABLE fixture (marker INTEGER)")
        db.execute("INSERT INTO fixture VALUES (?)", (marker,))
        db.commit()
        return db

    with create_database(legacy, 0) as first:
        stage.mkdir()
        result = subprocess.run(
            [sys.executable, exporter], env=env, capture_output=True
        )
        assert result.returncode != 0
        assert b"missing or shared database" in result.stderr
        assert not (stage / "wealthfolio.tar").exists()
        (stage / "data").rmdir()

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
            with sqlite3.connect(restored) as db:
                assert db.execute("PRAGMA quick_check").fetchall() == [("ok",)]
                assert db.execute("SELECT marker FROM fixture").fetchall() == [(i,)]
    first.close()
