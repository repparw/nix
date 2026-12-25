#!/usr/bin/env python3
"""Inspect upstream fixes in the checked-out pins without publishing changes."""

import argparse
import base64
import json
import re
import subprocess
from pathlib import Path

from upstream_cleanup import module_path

ROOT = Path(__file__).resolve().parents[2]
REGISTRY_PATH = Path("modules/aspects/upstream/watchers.json")


def api(endpoint):
    result = subprocess.run(
        ["gh", "api", endpoint], capture_output=True, text=True, timeout=45, check=True
    )
    return json.loads(result.stdout)


def source(repository, path, revision):
    data = api(f"repos/{repository}/contents/{path}?ref={revision}")
    return base64.b64decode(data["content"], validate=False).decode()


def contains(repository, merge, revision):
    comparison = api(f"repos/{repository}/compare/{merge}...{revision}")
    return (
        comparison.get("status") in ("ahead", "identical")
        and comparison["merge_base_commit"]["sha"] == merge
    )


def pin(lock, input_name):
    node = lock["nodes"][lock.get("root", "root")]["inputs"][input_name]
    # Root inputs are direct references. Reject unsupported lock shapes.
    return lock["nodes"][node]["locked"]["rev"]


def source_ref(text):
    rev = re.search(r'\brev\s*=\s*"([^"]+)";', text)
    if rev:
        return rev.group(1)
    version = re.search(r'\bversion\s*=\s*"([^"]+)";', text)
    tag = re.search(r'\btag\s*=\s*"([^"]+)";', text)
    if version and re.search(r"\btag\s*=\s*finalAttrs.version\s*;", text):
        return version.group(1)
    if not version or not tag:
        raise ValueError("package source ref is not a literal revision or version tag")
    return (
        tag.group(1)
        .replace("${finalAttrs.version}", version.group(1))
        .replace("${version}", version.group(1))
    )


def detect(spec, lock):
    repo = spec["repo"]
    revision = pin(lock, spec["input"])
    if "pr" in spec:
        pr = api(f"repos/{repo}/pulls/{spec['pr']}")
        if not pr["merged"]:
            return "waiting-upstream"
        fix = pr["merge_commit_sha"]
    else:
        fix = spec["commit"]
        package = spec["package"]
        path = f"pkgs/by-name/{package[:2]}/{package}/package.nix"
        revision = source_ref(source("NixOS/nixpkgs", path, revision))
    return "PINNED-READY" if contains(repo, fix, revision) else "merged-not-pinned"


def inspect(name, spec, lock):
    try:
        if not (ROOT / module_path(name)).exists():
            return "completed"
        return detect(spec, lock)
    except (
        subprocess.SubprocessError,
        OSError,
        ValueError,
        KeyError,
        TypeError,
    ) as error:
        # Do not echo raw transport output, which can contain credentials.
        return f"unavailable ({type(error).__name__})"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    lock = json.loads((ROOT / "flake.lock").read_text())
    registry = json.loads((ROOT / REGISTRY_PATH).read_text())
    results = {name: inspect(name, spec, lock) for name, spec in registry.items()}
    if args.json:
        print(json.dumps(results, sort_keys=True))
    else:
        for name, status in results.items():
            print(f"{name}: {status}")


if __name__ == "__main__":
    main()
