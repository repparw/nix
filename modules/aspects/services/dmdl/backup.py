import os
import shutil
import sqlite3
import tarfile
from contextlib import closing
from pathlib import Path

MAGIC = b"SQLite format 3\0"
src = Path(os.environ["DMDL_SRC"]).resolve(strict=True)
stage = Path(os.environ["DMDL_STAGE"])
stage.mkdir(parents=True, exist_ok=True)
data_stage = stage / "data"
data_stage.mkdir(mode=0o700)

db = src / "dmdl.db"
if not db.is_file():
    raise RuntimeError("dmdl database is missing")
with db.open("rb") as fh:
    if fh.read(16) != MAGIC:
        raise RuntimeError("dmdl database is not a SQLite database")

snapshot = data_stage / "dmdl.db"
with closing(sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=30)) as conn:
    conn.execute("VACUUM INTO ?", (str(snapshot),))
with closing(sqlite3.connect(f"file:{snapshot}?mode=ro&immutable=1", uri=True)) as conn:
    if conn.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
        raise RuntimeError("SQLite quick_check failed")

aria2_src = src / "aria2"
if aria2_src.is_dir():
    for root, _dirs, files in os.walk(aria2_src):
        for name in files:
            src_file = Path(root) / name
            if src_file.is_symlink() or not src_file.is_file():
                continue
            relative = src_file.resolve().relative_to(aria2_src.resolve())
            dst_file = data_stage / "aria2" / relative
            dst_file.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src_file, dst_file)

archive = stage / "dmdl.tar.gz"
with tarfile.open(archive, "w:gz") as tar:
    tar.add(data_stage, arcname="data")
