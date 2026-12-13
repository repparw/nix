import os
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

exporter = Path(sys.argv[1]).resolve()
os.umask(0o077)

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    src = root / "installation"
    (src / "aria2").mkdir(parents=True)
    db = sqlite3.connect(src / "dmdl.db")
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("CREATE TABLE fixture (marker INTEGER)")
    db.execute("INSERT INTO fixture VALUES (7)")
    db.commit()
    db.close()
    (src / "aria2" / "aria2.session").write_text("fixture-session\n")

    stage = root / "stage"
    env = dict(os.environ, DMDL_SRC=str(src), DMDL_STAGE=str(stage))
    subprocess.run([sys.executable, exporter], env=env, check=True)

    archive = stage / "dmdl.tar.gz"
    assert archive.is_file() and archive.stat().st_size > 0
    restore = root / "restore"
    restore.mkdir()
    with tarfile.open(archive) as tar:
        assert not any(n.endswith(("-wal", "-shm", "-journal")) for n in tar.getnames())
        tar.extractall(restore, filter="data")
    assert (restore / "data/aria2/aria2.session").read_text() == "fixture-session\n"
    with sqlite3.connect(restore / "data/dmdl.db") as restored:
        assert restored.execute("PRAGMA quick_check").fetchall() == [("ok",)]
        assert restored.execute("SELECT marker FROM fixture").fetchall() == [(7,)]

    # A missing database must fail rather than publish an empty archive.
    (src / "dmdl.db").unlink()
    result = subprocess.run(
        [sys.executable, exporter],
        env=dict(env, DMDL_STAGE=str(root / "stage2")),
        capture_output=True,
    )
    assert result.returncode != 0
    assert b"dmdl database is missing" in result.stderr
