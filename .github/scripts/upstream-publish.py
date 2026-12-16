#!/usr/bin/env python3
"""Publish independent cleanup candidates from the checked-out main revision."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

from upstream_cleanup import module_path, remove_module

ROOT = Path(__file__).resolve().parents[2]


def run(*args, cwd=ROOT, env=None):
    return subprocess.run(
        args, cwd=cwd, check=True, capture_output=True, text=True, timeout=120, env=env
    ).stdout.strip()


def gh_json(*args):
    return json.loads(run("gh", *args))


def arm_automerge(repo, number):
    # GitHub merges the candidate exactly when the required checks pass and
    # the branch is current with main (strict up-to-date protection). A
    # repeat request on an already-armed candidate is not an error.
    try:
        run("gh", "pr", "merge", str(number), "--repo", repo, "--squash", "--auto")
    except subprocess.CalledProcessError as error:
        output = (error.stdout or "") + (error.stderr or "")
        if "already" not in output.lower():
            raise ValueError(
                f"auto-merge request failed: {output.strip()[:200]}"
            ) from None


def expected_tree(candidate, base, path):
    # Reconstruct the exact tree after deleting a tracked workaround file.
    environment = {
        **os.environ,
        "GIT_INDEX_FILE": str(candidate.parent / f"expected-index-{base[:8]}"),
    }
    run("git", "cat-file", "-e", f"{base}:{path}", cwd=candidate)
    run("git", "read-tree", base, cwd=candidate, env=environment)
    run("git", "update-index", "--force-remove", path, cwd=candidate, env=environment)
    return run("git", "write-tree", cwd=candidate, env=environment)


def publish(name, repo):
    path = module_path(name)
    paths = {path}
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
    remote = run("git", "ls-remote", "--heads", "origin", f"refs/heads/{branch}")
    sha = remote.split()[0] if remote else None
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
    with tempfile.TemporaryDirectory(prefix="upstream-candidate-") as directory:
        candidate = Path(directory) / "checkout"
        if sha:
            run("git", "fetch", "--quiet", "origin", f"refs/heads/{branch}")
            run("git", "worktree", "add", "--detach", str(candidate), sha)
        else:
            run("git", "worktree", "add", "--detach", str(candidate), "HEAD")
        try:
            if sha:
                # The candidate must equal the recipe applied to current main.
                # An automation-authored tip that predates a main advance is
                # refreshed onto main and revalidated; anything else needs
                # review, and is never overwritten.
                run(
                    "git",
                    "fetch",
                    "--quiet",
                    "origin",
                    "refs/heads/main",
                    cwd=candidate,
                )
                main_sha = run("git", "rev-parse", "FETCH_HEAD", cwd=candidate)
                branch_tree = run("git", "rev-parse", "HEAD^{tree}", cwd=candidate)
                parent = run("git", "rev-parse", "HEAD^", cwd=candidate)
                if parent != main_sha:
                    original = run(
                        "git", "rev-parse", f"{parent}:{path}", cwd=candidate
                    )
                    current = run(
                        "git", "rev-parse", f"{main_sha}:{path}", cwd=candidate
                    )
                    if original != current:
                        raise ValueError("workaround changed on main; needs review")
                main_expected = expected_tree(candidate, main_sha, path)
                if branch_tree != main_expected:
                    tip_expected = expected_tree(candidate, "HEAD^", path)
                    single = run(
                        "git", "rev-list", "--count", "HEAD^..HEAD", cwd=candidate
                    )
                    if branch_tree != tip_expected or single != "1":
                        raise ValueError(
                            "candidate differs from the exact cleanup recipe"
                        )
                    run(
                        "git",
                        "checkout",
                        "--quiet",
                        "--detach",
                        main_sha,
                        cwd=candidate,
                    )
                    remove_module(name, candidate)
                    changed = set(
                        run(
                            "git", "diff", "--cached", "--name-only", cwd=candidate
                        ).splitlines()
                    )
                    if changed != paths:
                        raise ValueError("cleanup changed unexpected paths")
                    run(
                        "git",
                        "-c",
                        "user.name=github-actions[bot]",
                        "-c",
                        "user.email=41898282+github-actions[bot]@users.noreply.github.com",
                        "-c",
                        "core.hooksPath=/dev/null",
                        "commit",
                        "-m",
                        f"fix(upstream): retire {name} workaround",
                        cwd=candidate,
                    )
                    refreshed = run("git", "rev-parse", "HEAD", cwd=candidate)
                    run(
                        "git",
                        "push",
                        f"--force-with-lease=refs/heads/{branch}:{sha}",
                        "origin",
                        f"HEAD:refs/heads/{branch}",
                        cwd=candidate,
                    )
                    sha = refreshed
            else:
                remove_module(name, candidate)
                changed = set(
                    run(
                        "git", "diff", "--cached", "--name-only", cwd=candidate
                    ).splitlines()
                )
                if changed != paths:
                    raise ValueError("cleanup changed unexpected paths")
                run(
                    "git",
                    "-c",
                    "user.name=github-actions[bot]",
                    "-c",
                    "user.email=41898282+github-actions[bot]@users.noreply.github.com",
                    "-c",
                    "core.hooksPath=/dev/null",
                    "commit",
                    "-m",
                    f"fix(upstream): retire {name} workaround",
                    cwd=candidate,
                )
                sha = run("git", "rev-parse", "HEAD", cwd=candidate)
                # Require the branch to be absent, including races with another writer.
                run(
                    "git",
                    "push",
                    f"--force-with-lease=refs/heads/{branch}:",
                    "origin",
                    f"HEAD:refs/heads/{branch}",
                    cwd=candidate,
                )
            if prs:
                number = prs[0]["number"]
            else:
                # This also recovers a published branch whose PR creation failed.
                body = Path(directory) / "body.md"
                body.write_text(
                    f"Retires the {name} workaround after the upstream fix reached "
                    "the flake's checked-out pin.\n\n"
                    f"Removed file: `{path}`.\n"
                    f"Candidate: `{sha}`.\n\n"
                    "CI validates the exact revision, evaluates the fleet, and runs "
                    "the package-specific checks. Auto-merge fires when the required "
                    "checks pass and main has not moved; a stale or changed candidate "
                    "requires review.\n"
                )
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
                    "--body-file",
                    str(body),
                )
                number = int(url.rsplit("/", 1)[1])
            arm_automerge(repo, number)
            return {"pr": number, "sha": sha, "status": "automerge-armed"}
        finally:
            run("git", "worktree", "remove", "--force", str(candidate))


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
