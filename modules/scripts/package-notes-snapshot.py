"""Read active package versions for the upgrade hook. Writes only to stdout."""

import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys


def version(system):
    info = json.loads(
        subprocess.check_output([system / "sw/bin/nixos-version", "--json"])
    )
    if not re.fullmatch(r"[0-9a-f]{40}", info.get("configurationRevision") or ""):
        raise ValueError("expected an exact configuration revision")
    return info


def package_version(name, targets):
    # A release such as systemd 263 has no minor component. Keep the exact
    # spelling, including calendar versions such as niri 26.04.
    number = (
        r"\d{1,6}(?:\.\d{1,6}){0,3}"
        if name == "systemd"
        else r"\d{1,6}(?:\.\d{1,6}){1,3}"
    )
    pattern = re.compile(rf"/nix/store/[a-z0-9]{{32}}-{name}-({number})(?:/|$)")
    versions = {m[1] for target in targets if (m := pattern.match(str(target)))}
    return versions.pop() if len(versions) == 1 else None


def snapshot(root=Path("/")):
    active = (root / "run/current-system").resolve(strict=True)
    booted = (root / "run/booted-system").resolve(strict=True)
    profile = (root / "nix/var/nix/profiles/system").resolve(strict=True)
    packages = {}
    # Follow selected binaries rather than guessing which dependency in a
    # closure diff is in use. Skip ambiguous, missing or unversioned builds.
    for name, path in {
        "systemd": active / "systemd",
        "nix": active / "sw/bin/nix",
        "mesa": root / "run/opengl-driver/lib/libEGL_mesa.so.0",
        "firefox": active / "etc/profiles/per-user/repparw/bin/firefox",
        "neovim": active / "sw/bin/nvim",
        "niri": active / "sw/bin/niri",
        "heroic": active / "sw/bin/heroic",
        "moonshine": active / "sw/bin/moonshine",
    }.items():
        if not path.exists():
            continue
        targets = [path.resolve(strict=True)]
        if path.is_symlink():
            targets.append(path.readlink())
        if value := package_version(name, targets):
            packages[name] = value
    system = version(active)
    boot = version(booted)
    target = version(profile)["configurationRevision"]
    if (
        (root / "run/current-system").resolve(strict=True) != active
        or (root / "run/booted-system").resolve(strict=True) != booted
        or (root / "nix/var/nix/profiles/system").resolve(strict=True) != profile
    ):
        raise RuntimeError("active generation changed during snapshot")
    return {
        "host": socket.gethostname(),
        "revision": system["configurationRevision"],
        "profileActive": profile == active,
        "profileRevision": target,
        "profilePath": str(profile),
        "bootActive": booted == active,
        "bootRevision": boot["configurationRevision"],
        "kernel": boot["kernelVersion"],
        "packages": packages,
    }


def receipt(mode, env, current, prior):
    if mode == "before":
        return {"invocation": env["INVOCATION_ID"], "before": current}
    if prior["before"]["host"] != current["host"]:
        raise ValueError("host mismatch")
    if mode == "success":
        # systemd supplies MONITOR_* to a dedicated OnSuccess= unit.
        if (
            env["MONITOR_UNIT"] != "nixos-upgrade.service"
            or env["MONITOR_SERVICE_RESULT"] != "success"
            or env["MONITOR_EXIT_CODE"] != "exited"
            or env["MONITOR_EXIT_STATUS"] != "0"
            or env["MONITOR_INVOCATION_ID"] != prior["invocation"]
        ):
            raise ValueError("missing matching upgrade success")
        return {
            **prior,
            "unit": env["MONITOR_UNIT"],
            "result": "success",
            "target": current["profileRevision"],
            "after": current,
        }
    if (
        mode == "confirm-boot"
        and prior["unit"] == "nixos-upgrade.service"
        and prior["result"] == "success"
        and prior["after"]["host"] == current["host"]
        and prior["after"]["profileRevision"] == prior["target"]
        # A rebuild can share the staged revision without being its closure.
        and current.get("profilePath")
        and current["profilePath"] == prior["after"].get("profilePath")
        and current["bootActive"]
        and current["profileActive"]
        and current["revision"]
        == current["bootRevision"]
        == current["profileRevision"]
        == prior["target"]
    ):
        return {**prior, "after": current}
    raise ValueError("expected a matching successful boot")


if __name__ == "__main__":
    (mode,) = sys.argv[1:]
    print(
        json.dumps(
            receipt(
                mode,
                os.environ,
                snapshot(),
                None if mode == "before" else json.load(sys.stdin),
            ),
            sort_keys=True,
        )
    )
