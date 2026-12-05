#!/usr/bin/env python3
"""Pre-publication watcher planner. No writes or cleanup publication in plan mode.

Reads candidate locks before fast-forward. Apply-coupled workarounds must
be cleaned up in the same validated lock candidate.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess

from upstream_cleanup import remove_module

ROOT = Path(__file__).resolve().parents[2]
REGISTRY = ROOT / "modules/aspects/upstream/watchers.json"

TARBALL_REVISION_RE = re.compile(
    r"/(?:nixos|nixpkgs)-[^/]+\.([0-9a-f]{7,40})/nixexprs\.tar\.[^/?#]+(?:$|[?#])"
)


def pin(lock, name):
    root = lock.get("root", "root")
    node = lock["nodes"][root]["inputs"][name]
    locked = lock["nodes"][node]["locked"]
    if "rev" in locked:
        rev = locked["rev"]
        if not isinstance(rev, str) or not rev:
            raise ValueError(f"empty revision for {name}")
        return rev
    if locked.get("type") == "tarball":
        match = TARBALL_REVISION_RE.search(locked.get("url", ""))
        if match:
            return match.group(1)
        raise ValueError(f"cannot extract revision from tarball URL for {name}")
    raise KeyError("rev")



PROBE_PHASES = ["unpackPhase", "patchPhase", "installPhase"]


def nix_probe_expression(attribute):
    # This probe checks source compatibility; binary checks belong to full builds.
    phases = " ".join(f'"{phase}"' for phase in PROBE_PHASES)
    return (
        'let f = builtins.getFlake (builtins.getEnv "UPSTREAM_WATCH_ROOT"); '
        f'probed = (f.{attribute}).overrideAttrs (_: {{ '
        f'phases = [ {phases} ]; '
        'installPhase = "mkdir -p $out; touch $out/probed"; '
        '}); '
        'in if ((probed ? patches) && probed.patches != [ ]) '
        '|| ((probed ? prePatch) && probed.prePatch != "") '
        '|| ((probed ? postPatch) && probed.postPatch != "") '
        'then probed else throw "probe target does not carry the apply-coupled workaround"'
    )


def nix_build_ok(attribute):
    expression = nix_probe_expression(attribute)
    result = subprocess.run(
        ["nix", "build", "--impure", "--no-link", "--no-write-lock-file",
         "--print-out-paths", "--expr", expression],
        env={**os.environ, "UPSTREAM_WATCH_ROOT": str(ROOT)},
        capture_output=True, text=True, timeout=1800,
    )
    return result.returncode == 0, (result.stderr or "")[-300:]

def plan(old, candidate, registry, readiness_fn=None, probe_fn=None,
         build_probe=True):
    """Divert lock publication when an apply-coupled cleanup must ride it.

    readiness_fn(name) -> status string, evaluated against the candidate tree.
    probe_fn(attribute) -> (ok, detail), building the patched fleet package
    with stubbed compile phases. With build_probe=False the probe is skipped
    (fixture mode).
    """
    probe_fn = probe_fn or nix_build_ok

    for name, spec in registry.items():
        if spec["mode"] not in ("post-lock", "notify-only"):
            raise ValueError(f"unsupported watcher mode: {name}")
        coupling = spec.get("coupling")
        if coupling is not None and coupling not in ("apply", "bundle"):
            raise ValueError(f"unsupported watcher coupling: {name}")
        if coupling == "bundle":
            if spec["mode"] != "post-lock":
                raise ValueError(f"{name}: bundle coupling requires post-lock mode")
            if spec.get("validation"):
                raise ValueError(f"{name}: bundle coupling is only for ungated PR waits")
            if not spec.get("repo") or not spec.get("pr"):
                raise ValueError(f"{name}: bundle coupling requires declarative repo and pr")

    moved_inputs = {}
    def input_moved(input_name):
        if input_name not in moved_inputs:
            moved_inputs[input_name] = pin(old, input_name) != pin(candidate, input_name)
        return moved_inputs[input_name]

    atomic_names = []
    apply_names = [name for name, spec in registry.items() if spec.get("coupling") == "apply"]
    bundle_names = [name for name, spec in registry.items() if spec.get("coupling") == "bundle"]
    moved_coupled = [
        name for name in (*apply_names, *bundle_names)
        if input_moved(registry[name]["input"])
    ]
    # No coupled workaround can become newly ready if its input pin did not
    # change. Inspect exactly the relevant watchers once per candidate.
    if moved_coupled and readiness_fn is None:
        statuses = _candidate_readiness(moved_coupled)
        readiness_fn = statuses.__getitem__

    for name in apply_names:
        spec = registry[name]
        if spec["mode"] != "post-lock":
            raise ValueError(f"{name}: apply coupling requires post-lock mode")
        if not input_moved(spec["input"]):
            continue
        status = readiness_fn(name)
        if isinstance(status, str) and status.startswith("unavailable"):
            return {"action": "blocked", "atomic": [],
                    "reason": f"{name} readiness unavailable: {status}"}
        if status == "completed":
            continue  # the workaround is already gone from the candidate tree
        if status == "PINNED-READY":
            atomic_names.append(name)
        elif build_probe:
            ok, detail = probe_fn(spec["probe"])
            if not ok:
                return {"action": "blocked", "atomic": [],
                        "reason": f"{name} workaround no longer applies to the candidate pin: {detail}"}

    for name in bundle_names:
        spec = registry[name]
        if not input_moved(spec["input"]):
            continue
        status = readiness_fn(name)
        if isinstance(status, str) and status.startswith("unavailable"):
            return {"action": "blocked", "atomic": [],
                    "reason": f"{name} readiness unavailable: {status}"}
        if status == "PINNED-READY":
            atomic_names.append(name)

    if atomic_names:
        # The combined candidate merge-automates under the #265 policy:
        # GitHub merges exactly when the required checks pass and the
        # branch is strict up-to-date with main. The registry checker is
        # the sole landing decision; the cleanup is declarative.
        return {"action": "atomic", "atomic": sorted(atomic_names),
                "automerge": True,
                "reason": "candidate requires coupled lock and cleanup publication"}
    return {"action": "normal", "atomic": [], "reason": "no atomic cleanup required"}


def _candidate_readiness(names):
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "candidate-readiness", ROOT / ".github/scripts/upstream-readiness.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    lock = json.loads((ROOT / "flake.lock").read_text())
    return {name: module.inspect(name, lock) for name in names}

def apply_recipe(name, spec):
    """Stage removal of the exact self-contained workaround file."""
    remove_module(name, spec, ROOT)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    planning = sub.add_parser("plan")
    planning.add_argument("--old", type=Path, required=True)
    planning.add_argument("--candidate", type=Path, required=True)

    planning.add_argument("--registry", type=Path, default=REGISTRY)
    cleaning = sub.add_parser("apply")
    cleaning.add_argument("--id", required=True)

    cleaning.add_argument("--registry", type=Path, default=REGISTRY)
    args = parser.parse_args()
    if args.command == "apply":
        registry = json.loads(args.registry.read_text())

        spec = registry.get(args.id, {})
        if spec.get("coupling") not in ("apply", "bundle"):
            raise SystemExit(f"{args.id} is not a coupled cleanup")
        apply_recipe(args.id, spec)
        return
    result = plan(json.loads(args.old.read_text()),
                  json.loads(args.candidate.read_text()),
                  json.loads(args.registry.read_text()))
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
