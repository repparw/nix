"""Check the recipient policy against SOPS metadata without decrypting files."""

import re
import sys
from pathlib import Path

import yaml


policy = yaml.safe_load(Path(sys.argv[1]).read_text())
rules = policy["creation_rules"]
for rule in rules:
    groups = rule["key_groups"]
    if len(groups) != 1 or set(groups[0]) != {"age"}:
        sys.exit(f"{rule['path_regex']}: expected one age key group")
    recipients = groups[0]["age"]
    if not recipients or not all(key.startswith("age1pq1") for key in recipients):
        sys.exit(f"{rule['path_regex']}: expected only hybrid age recipients")
    if len(set(recipients)) != len(recipients):
        sys.exit(f"{rule['path_regex']}: duplicate age recipient")

root = Path(sys.argv[2])
for file in root.rglob("*.sops.yaml"):
    path = f"secrets/{file.relative_to(root)}"
    matches = [rule for rule in rules if re.search(rule["path_regex"], path)]
    if len(matches) != 1:
        sys.exit(f"{path}: expected exactly one creation rule")
    expected = matches[0]["key_groups"][0]["age"]
    metadata = yaml.safe_load(file.read_text())["sops"]
    actual = [entry["recipient"] for entry in metadata["age"]]
    if sorted(actual) != sorted(expected):
        sys.exit(f"{path}: recipient mismatch, run sops updatekeys")
