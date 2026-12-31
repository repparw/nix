"""Reject incomplete Restic uploads before marking a Drive snapshot complete."""

import json
from pathlib import Path
import sys

manifest, home = map(Path, sys.argv[1:])
# Resolve the producer's "current" symlink to the generation Restic archived.
manifest = manifest.resolve(strict=True)
expected = {
    manifest,
    *(manifest.parent / db for db in json.loads(manifest.read_text())["sqlite"]),
}
expected.update(path for path in home.rglob("*") if path.is_file())
missing = {str(path): path.stat().st_size for path in expected}
for node in map(json.loads, sys.stdin):
    if node.get("type") == "file" and missing.get(node["path"]) == node.get("size", 0):
        del missing[node["path"]]
if missing:
    sys.exit(f"Missing or truncated snapshot files: {sorted(missing)}")
