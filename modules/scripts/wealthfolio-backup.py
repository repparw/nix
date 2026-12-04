import json
import os
import shutil
import sqlite3
import tarfile
from pathlib import Path
from uuid import UUID

MAGIC = b"SQLite format 3\0"
src = Path(os.environ["WF_SRC"]).resolve(strict=True)
key = Path(os.environ["WF_KEY"])
stage = Path(os.environ["WF_STAGE"])
data_stage = stage / "data"
data_stage.mkdir(mode=0o700)

def read_optional(path):
    try:
        return path.read_bytes()
    except FileNotFoundError:
        return None


metadata = {
    Path("profiles.json"): (src / "profiles.json").read_bytes(),
    Path("secrets.json"): read_optional(src / "secrets.json"),
}
key_bytes = key.read_bytes()
if not key_bytes:
    raise RuntimeError("empty Wealthfolio encryption key")

registry = json.loads(metadata[Path("profiles.json")])
profiles = registry["profiles"]
ids = {str(UUID(profile["id"])) for profile in profiles}
default = registry["defaultProfileId"]
if registry["version"] != 1 or not ids or len(ids) != len(profiles) or default not in ids:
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
        raise RuntimeError("missing or shared database for a registered Wealthfolio profile")
    expected.add(path)

snapshots = set()
for root, dirs, files in os.walk(src):
    rel_root = Path(root).relative_to(src)
    dirs[:] = [d for d in dirs if d not in ("scratch", "backups")]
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
            if src_file.resolve().relative_to(src) != relative:
                raise RuntimeError("database path is not local to its archive location")
            with src_file.open("rb") as fh:
                if fh.read(16) != MAGIC:
                    raise RuntimeError(
                        f"unsupported non-plaintext SQLite database (SQLCipher?): {src_file}"
                    )
            conn = sqlite3.connect(f"file:{src_file}?mode=ro", uri=True, timeout=30)
            try:
                escaped = str(dst_file).replace(chr(39), chr(39) * 2)
                conn.execute(f"VACUUM INTO '{escaped}'")
            finally:
                conn.close()
            chk = sqlite3.connect(f"file:{dst_file}?mode=ro&immutable=1", uri=True)
            try:
                if chk.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                    raise RuntimeError(f"SQLite quick_check failed: {dst_file}")
            finally:
                chk.close()
            snapshots.add(relative)
        else:
            shutil.copy2(src_file, dst_file)

if not expected <= snapshots:
    raise RuntimeError("archive is missing a registered Wealthfolio database snapshot")

for relative, contents in metadata.items():
    if read_optional(src / relative) != contents:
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
