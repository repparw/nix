#!/usr/bin/env python3
"""Publish independent cleanup candidates from the checked-out main revision."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

from upstream_cleanup import module_path

ROOT = Path(__file__).resolve().parents[2]


def run(*args, cwd=ROOT, env=None):
    return subprocess.run(
        args, cwd=cwd, check=True, capture_output=True, text=True, timeout=120, env=env
    ).stdout.strip()


def gh_json(*args):
    return json.loads(run("gh", *args))


def arm_automerge(repo, number):
    # A repeat request on an already-armed candidate is not an error.
    try:
        run("gh", "pr", "merge", str(number), "--repo", repo, "--squash", "--auto")
    except subprocess.CalledProcessError as error:
        output = (error.stdout or "") + (error.stderr or "")
        if "already" not in output.lower():
            raise ValueError(
                f"auto-merge request failed: {output.strip()[:200]}"
            ) from None


def cleanup_tree(base, path):
    # Use the same single-file deletion for verification and publication.
    run("git", "cat-file", "-e", f"{base}:{path}")
    with tempfile.TemporaryDirectory(prefix="upstream-index-") as directory:
        env = {**os.environ, "GIT_INDEX_FILE": str(Path(directory) / "index")}
        run("git", "read-tree", base, env=env)
        run("git", "update-index", "--force-remove", path, env=env)
        return run("git", "write-tree", env=env)


def push_cleanup(name, path, branch, base, previous):
    if previous:
        run("git", "fetch", "--quiet", "origin", f"refs/heads/{branch}")
        (parent,) = run("git", "show", "-s", "--format=%P", previous).split()
        expected = cleanup_tree(parent, path)
        if run("git", "rev-parse", f"{previous}^{{tree}}") != expected:
            raise ValueError("candidate differs from the exact cleanup recipe")
        if parent == base:
            return previous
        if run("git", "rev-parse", f"{parent}:{path}") != run(
            "git", "rev-parse", f"{base}:{path}"
        ):
            raise ValueError("workaround changed on main; needs review")

    sha = run(
        "git",
        "-c",
        "user.name=github-actions[bot]",
        "-c",
        "user.email=41898282+github-actions[bot]@users.noreply.github.com",
        "commit-tree",
        cleanup_tree(base, path),
        "-p",
        base,
        "-m",
        f"fix(upstream): retire {name} workaround",
    )
    # An empty lease requires a new branch. A refresh must still own its tip.
    run(
        "git",
        "push",
        f"--force-with-lease=refs/heads/{branch}:{previous or ''}",
        "origin",
        f"{sha}:refs/heads/{branch}",
    )
    return sha


def publish(name, repo):
    path = module_path(name)
    branch = f"automation/upstream-{name}"
    prs = gh_json(
        "pr",
        "list",
        "--repo",
        repo,
        "--head",
        branch,
        "--base",
        "main",
        "--state",
        "open",
        "--json",
        "number,headRefOid",
    )
    remote = run(
        "git",
        "ls-remote",
        "--heads",
        "origin",
        "refs/heads/main",
        f"refs/heads/{branch}",
    )
    refs = {ref: sha for sha, ref in (line.split() for line in remote.splitlines())}
    base = run("git", "rev-parse", "HEAD")
    if refs.get("refs/heads/main") != base:
        raise ValueError("main advanced since readiness was checked")
    sha = refs.get(f"refs/heads/{branch}")
    if prs and (len(prs) != 1 or not sha or prs[0]["headRefOid"] != sha):
        raise ValueError("open PR and remote branch disagree")
    if not prs:
        # Check before branch creation, including a closed PR whose branch was
        # deleted. Rejected candidates must not recreate an orphan branch.
        previous = gh_json(
            "pr",
            "list",
            "--repo",
            repo,
            "--head",
            branch,
            "--state",
            "closed",
            "--json",
            "number",
        )
        if previous:
            raise ValueError("branch belongs to a closed PR; needs review")
    sha = push_cleanup(name, path, branch, base, sha)
    if prs:
        number = prs[0]["number"]
    else:
        # Also recovers a published branch whose PR creation failed.
        url = run(
            "gh",
            "pr",
            "create",
            "--repo",
            repo,
            "--base",
            "main",
            "--head",
            branch,
            "--title",
            f"fix(upstream): retire {name} workaround",
            "--body",
            f"Remove `{path}` now that the pinned input contains the upstream fix.\n\n"
            f"CI checks candidate `{sha}` before auto-merge.",
        )
        number = int(url.rsplit("/", 1)[1])
    arm_automerge(repo, number)
    return {"pr": number, "sha": sha, "status": "automerge-armed"}


def sweep(registry, readiness, repo):
    results = {}
    failed = False
    for name in registry:
        status = readiness.get(name, "unavailable (missing detector)")
        try:
            if status == "PINNED-READY":
                results[name] = publish(name, repo)
            else:
                results[name] = {"status": status}
                if status.startswith("unavailable"):
                    failed = True
        except (
            subprocess.SubprocessError,
            OSError,
            ValueError,
            KeyError,
            TypeError,
        ) as error:
            # Avoid emitting transport output or credentials from subprocesses.
            results[name] = {"status": f"needs-attention ({type(error).__name__})"}
            failed = True
    return results, failed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--readiness", type=Path, required=True)
    args = parser.parse_args()
    registry = json.loads((ROOT / "modules/aspects/upstream/watchers.json").read_text())
    readiness = json.loads(args.readiness.read_text())
    repo = os.environ["GH_REPO"]
    results, failed = sweep(registry, readiness, repo)
    print(json.dumps(results, indent=2, sort_keys=True))
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as output:
            output.write(
                "\n### Independent upstream watchers\n\n```json\n"
                + json.dumps(results, indent=2, sort_keys=True)
                + "\n```\n"
            )
    raise SystemExit(1 if failed else 0)


if __name__ == "__main__":
    main()
