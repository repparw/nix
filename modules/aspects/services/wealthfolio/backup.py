import json
import os
import tarfile
from pathlib import Path
from uuid import UUID

from backup_tree import copy_tree, secure_open

src = Path(os.environ["WF_SRC"]).resolve(strict=True)
key = Path(os.environ["WF_KEY"])
stage = Path(os.environ["WF_STAGE"]).resolve()
data_stage = stage / "data"


def read_regular_file(relative):
    with os.fdopen(secure_open(src / relative, os.O_RDONLY), "rb") as fh:
        return fh.read()


def read_optional(relative):
    try:
        return read_regular_file(relative)
    except FileNotFoundError:
        return None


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

copy_tree(
    src,
    data_stage,
    required=expected,
    exclude={*metadata, Path("scratch"), Path("backups")},
    strict=True,
)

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
