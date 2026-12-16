#!/usr/bin/env python3
"""Inspect upstream fixes in the checked-out pins without publishing changes."""

import argparse
import base64
import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
REGISTRY_PATH = Path("modules/aspects/upstream/watchers.json")


def load_registry():
    return json.loads((ROOT / REGISTRY_PATH).read_text())


# Watcher IDs identify their temporary files without a separate path registry.
WORKAROUNDS = {
    name: (f"modules/aspects/upstream/{name}.nix", None)
    for name, spec in load_registry().items()
    if spec["mode"] == "post-lock"
}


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


def package_contains(package, repository, merge, revision):
    package_text = source(
        "NixOS/nixpkgs", f"pkgs/by-name/{package[:2]}/{package}/package.nix", revision
    )
    return contains(repository, merge, source_ref(package_text))


def t3code_yaml_matches(*command):
    # Probe the opt-in feature without enabling it for normal fleet evaluations.
    expression = """
      let
        inputs = (builtins.getFlake (toString ./.)).inputs;
        yaml = builtins.readFile inputs.t3code-linux;
        fallback = import (inputs.fromYaml + "/fromYaml.nix") { inherit (inputs.nixpkgs) lib; };
        assets = parse: let m = parse yaml; in {
          inherit (m) version;
          files = map (f: { inherit (f) url sha512; }) m.files;
        };
      in builtins ? fromYAML && assets builtins.fromYAML == assets fallback
    """
    result = subprocess.run(
        [
            *command,
            "eval",
            "--extra-experimental-features",
            "from-yaml",
            "--impure",
            "--no-update-lock-file",
            "--json",
            "--expr",
            expression,
        ],
        cwd=ROOT,
        capture_output=True,
        text=True,
        timeout=120,
        check=True,
    )
    return json.loads(result.stdout) is True


def detect(name, lock):
    if name == "free-games-claimer":
        repo = "vogler/free-games-claimer"
        fix = "ecac99e583d3a100db8668953081c8af1df7356d"
        release = api(f"repos/{repo}/releases/latest")
        tag = release["tag_name"]
        if (
            release["draft"]
            or release["prerelease"]
            or not re.fullmatch(r"v[0-9]+(?:\.[0-9]+)*", tag)
        ):
            raise ValueError("unexpected claimer release")
        if not contains(repo, fix, tag):
            return "waiting-upstream"
        package = (ROOT / "modules/_packages/free-games-claimer.nix").read_text()
        revision = re.search(r'^    rev = "([0-9a-f]{40})";$', package, re.M)
        if not revision:
            raise ValueError("unexpected claimer source pin")
        if "-unstable-" not in package and contains(repo, tag, revision[1]):
            return "completed"
        return f"upstream-review-required:{tag}"
    if name == "tridactyl-reader":
        pr = api("repos/tridactyl/tridactyl/pulls/5515")
        if not pr.get("merged"):
            return "waiting-upstream"
        # The browser uses firefox-addons, not Nixpkgs' native messaging host.
        # Read its selected manifest through Nix; GitHub's contents API omits
        # the body of this >1 MB generated file.
        import os

        expression = """let f = builtins.getFlake (builtins.getEnv "UPSTREAM_WATCH_ROOT");
          input = f.inputs.firefox-addons;
          addons = builtins.fromJSON (builtins.readFile (input.outPath + "/firefox-addons-generated.json"));
          in { revision = input.rev;
            addons = builtins.filter (a: a.pname == "tridactyl-vim") addons; }"""
        result = subprocess.run(
            [
                "nix",
                "eval",
                "--impure",
                "--json",
                "--no-update-lock-file",
                "--expr",
                expression,
            ],
            env={**os.environ, "UPSTREAM_WATCH_ROOT": str(ROOT)},
            capture_output=True,
            text=True,
            timeout=120,
            check=True,
        )
        selected = json.loads(result.stdout)
        if (
            selected["revision"] != pin(lock, "firefox-addons")
            or len(selected["addons"]) != 1
        ):
            raise ValueError("cannot identify the pinned Tridactyl add-on")
        addon = selected["addons"][0]
        version = addon["version"]
        if addon["addonId"] != "tridactyl.vim@cmcaine.co.uk" or not re.fullmatch(
            r"[0-9]+\.[0-9]+\.[0-9]+", version
        ):
            raise ValueError("unexpected Tridactyl release metadata")
        return (
            "PINNED-READY"
            if contains("tridactyl/tridactyl", pr["merge_commit_sha"], version)
            else "merged-not-pinned"
        )
    if name == "glance-reddit-proxy":
        pr = api("repos/glanceapp/glance/pulls/1142")
        if not pr.get("merged"):
            return "waiting-upstream"
        revision = pin(lock, "nixpkgs")
        fixed = package_contains(
            "glance", "glanceapp/glance", pr["merge_commit_sha"], revision
        )
        return "PINNED-READY" if fixed else "merged-not-pinned"
    spec = load_registry().get(name, {})
    if "pr" in spec:
        repo = spec["repo"]
        number = spec["pr"]
        input_name = spec["input"]
        pr = api(f"repos/{repo}/pulls/{number}")
        if not pr.get("merged"):
            return "waiting-upstream"
        if name == "t3code-from-yaml":
            # The installer supplies CI's Nix independently of the fleet pin.
            if not t3code_yaml_matches("nix"):
                return "waiting-ci"
            if not t3code_yaml_matches(
                "nix",
                "shell",
                "--no-update-lock-file",
                ".#nixosConfigurations.alpha.config.nix.package",
                "-c",
                "nix",
            ):
                return "merged-not-pinned"
            return "PINNED-READY"
        return (
            "PINNED-READY"
            if contains(repo, pr["merge_commit_sha"], pin(lock, input_name))
            else "merged-not-pinned"
        )
    revision = pin(lock, "nixpkgs")
    if name == "wpaperd-fix":
        fixed = package_contains(
            "wpaperd",
            "danyspin97/wpaperd",
            "442b962df717dfb6e3d86a3a4bfd1111882323b8",
            revision,
        )
    else:
        raise ValueError(f"unknown watcher {name}")
    return "PINNED-READY" if fixed else "merged-not-pinned"


def inspect(name, lock):
    try:
        if name in WORKAROUNDS:
            relative, marker = WORKAROUNDS[name]
            path = ROOT / relative
            if (
                not path.exists()
                or marker is not None
                and marker not in path.read_text()
            ):
                return "completed"
        return detect(name, lock)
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
    # The registry owns watcher IDs and lifecycle policy. Detection never writes.
    registry = load_registry()
    results = {name: inspect(name, lock) for name in registry}
    if args.json:
        print(json.dumps(results, sort_keys=True))
    else:
        for name, status in results.items():
            print(f"{name}: {status}")


if __name__ == "__main__":
    main()
