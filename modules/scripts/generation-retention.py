"""Prune system generations, then collect unrooted store paths."""

import argparse
import fcntl
import os
from pathlib import Path
import re
import subprocess
import sys
import time


def command(*args):
    return subprocess.check_output(args, text=True).splitlines()


def env_int(name, default):
    raw = os.environ.get(name)
    if raw is None or raw == "":
        return default
    return int(raw)


def format_generations(numbers):
    return ",".join(map(str, sorted(numbers))) or "none"


def sweep_stale_roots(gcroots, protected_targets, max_age_days, now, remove):
    """Report (and optionally remove) abandoned top-level root links.

    Generational pruning alone never reclaims closures pinned by one-off
    root links from manual deploys and superseded controller iterations
    (pi-main-*, fleet-private-probe-*, pi-services-backup-send* were still
    rooted on the 40G nvme in November 2026). Only top-level symlinks are
    considered: fleet-update/, per-container/, auto/ and per-user/ are
    directories owned elsewhere, boot-critical links are protected by name,
    and links still resolving to the current or booted system stay regardless
    of age. With remove=False nothing is deleted, so plan mode can preview.
    """
    removed = []
    cutoff = now - max_age_days * 86400
    for entry in sorted(gcroots.iterdir()):
        if entry.name in ("booted-system", "current-system"):
            continue
        if not entry.is_symlink():
            continue
        try:
            stat = entry.lstat()
            resolved = entry.resolve(strict=True)
        except OSError:
            resolved = None
        if resolved is not None and resolved in protected_targets:
            continue
        if stat.st_mtime <= cutoff:
            if remove:
                try:
                    entry.unlink()
                except OSError as error:
                    print(
                        f"warning: could not remove stale root {entry}: {error}",
                        file=sys.stderr,
                    )
                    continue
            removed.append(entry.name)
    return removed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["plan", "apply"])
    parser.add_argument(
        "--keep", type=int, default=env_int("GENERATION_RETENTION_KEEP", 5)
    )
    parser.add_argument(
        "--root-age",
        type=int,
        default=env_int("GENERATION_RETENTION_ROOT_AGE", 14),
        help="sweep top-level gcroot links older than this many days",
    )
    parser.add_argument(
        "--profile", type=Path, default=Path("/nix/var/nix/profiles/system")
    )
    parser.add_argument("--current", type=Path, default=Path("/run/current-system"))
    parser.add_argument("--booted", type=Path, default=Path("/run/booted-system"))
    parser.add_argument("--gcroots", type=Path, default=Path("/nix/var/nix/gcroots"))
    parser.add_argument("--lock", type=Path, default=Path("/run/fleet-update.lock"))
    args = parser.parse_args()
    if args.keep < 2:
        parser.error("--keep must retain at least two system generations")

    with args.lock.open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print(
                "Generation retention deferred: another fleet operation holds the lock"
            )
            return

        current_target = args.current.resolve(strict=True)
        booted_target = args.booted.resolve(strict=True)
        protected = {current_target, booted_target}
        for name, target in [
            ("current-system", current_target),
            ("booted-system", booted_target),
        ]:
            if (args.gcroots / name).resolve(strict=True) != target:
                raise ValueError(f"GC root {name} does not protect its runtime system")
        swept = sweep_stale_roots(
            args.gcroots,
            protected,
            args.root_age,
            time.time(),
            remove=args.mode == "apply",
        )
        if swept:
            label = (
                "Swept stale gcroots:"
                if args.mode == "apply"
                else "Stale gcroots eligible for sweep:"
            )
            print(label, " ".join(sorted(swept)), flush=True)
        selected = args.profile.resolve(strict=True)
        generations = []
        pattern = re.compile(re.escape(args.profile.name) + r"-([0-9]+)-link")
        for link in args.profile.parent.iterdir():
            match = pattern.fullmatch(link.name)
            if match and link.is_symlink():
                generations.append((int(match[1]), link.resolve(strict=True)))
        if not generations or not any(target == selected for _, target in generations):
            raise ValueError("current profile has no valid generation link")
        generations.sort(reverse=True)
        keep = {number for number, _ in generations[: args.keep]}
        closures = {}
        for number, target in generations:
            closure = {
                Path(path)
                for path in command("nix-store", "--query", "--requisites", str(target))
            }
            closures[number] = closure
            if target == selected or protected.intersection(closure):
                keep.add(number)

        def matching_generations(target):
            direct = [number for number, path in generations if path == target]
            if direct:
                return direct
            return [number for number, closure in closures.items() if target in closure]

        booted_gens = matching_generations(booted_target)
        current_gens = matching_generations(current_target)
        selected_gens = matching_generations(selected)
        rollback = sorted(
            number
            for number, target in generations
            if number in keep and target != selected
        )
        prune = [str(number) for number, _ in generations if number not in keep]
        print(
            "Runtime generations:",
            f"booted={format_generations(booted_gens)}",
            f"current={format_generations(current_gens)}",
            f"selected={format_generations(selected_gens)}",
        )
        print("Retain system generations:", " ".join(map(str, sorted(keep))))
        print("Rollback generations:", " ".join(map(str, rollback)) or "none")
        print("Eligible system generations:", " ".join(prune) or "none", flush=True)
        if args.mode == "apply":
            if prune:
                subprocess.run(
                    [
                        "nix-env",
                        "--profile",
                        str(args.profile),
                        "--delete-generations",
                        *prune,
                    ],
                    check=True,
                )
            subprocess.run(["nix-collect-garbage"], check=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"Generation retention aborted: {error}", file=sys.stderr)
        sys.exit(1)
