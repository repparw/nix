#!/usr/bin/env python3
"""Run editable fleet scenarios with isolated Codex or OpenCode profiles."""

import argparse
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import tarfile
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import UTC, datetime
from pathlib import Path

from graders import changes, evaluate_check, files
from sandbox import run_agent

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
DEFAULT_MODEL = "opencode/deepseek-v4.1-flash-free"


def git(repo, *args):
    return subprocess.check_output(
        ["git", "-C", repo, *args],
        text=True,
        env={
            "PATH": os.environ["PATH"],
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
        },
    ).strip()


def copy_sources(repo, revision):
    if revision:
        archive = subprocess.check_output(
            [
                "git",
                "archive",
                revision,
                "--",
                ".",
                ":(exclude)evals",
                ":(exclude)secrets",
            ],
            cwd=ROOT,
        )
        with tarfile.open(fileobj=io.BytesIO(archive)) as source:
            source.extractall(
                repo, members=(m for m in source if m.isfile()), filter="data"
            )
        return
    for rel in git(ROOT, "ls-files", "-z").split("\0"):
        if not rel or rel.startswith(("evals/", "secrets/")):
            continue
        src = ROOT / rel
        if src.is_file() and not src.is_symlink():
            target = repo / rel
            target.parent.mkdir(exist_ok=True, parents=True)
            shutil.copy2(src, target)


def snapshot(repo, overlay, extra, revision=None):
    repo.mkdir()
    copy_sources(repo, revision)
    if overlay:
        for file in overlay.rglob("*"):
            rel = file.relative_to(overlay)
            if rel.parts[0] in {".git", "secrets", "evals"} or file.is_symlink():
                continue
            if file.is_file() and str(rel) not in ("system-prompt.md", "tool_shim.py"):
                target = repo / rel
                target.parent.mkdir(exist_ok=True, parents=True)
                shutil.copy2(file, target)
    for name, text in extra.items():
        path = repo / name
        if not path.resolve().is_relative_to(repo.resolve()) or ".git" in path.parts:
            raise ValueError(f"invalid fixture path {name}")
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_text(text)
    if not (repo / "CLAUDE.md").exists():
        (repo / "CLAUDE.md").symlink_to("AGENTS.md")
    git(repo, "init", "-q")
    git(repo, "add", "-f", ".")
    git(
        repo,
        "-c",
        "user.name=Eval",
        "-c",
        "user.email=eval@example.invalid",
        "commit",
        "-qm",
        "baseline",
    )
    return git(repo, "rev-parse", "HEAD^{tree}")


def profile(root, overlay, prompt, engine="opencode"):
    profile = root / "profile"
    profile.mkdir()

    def override(name, fallback):
        return overlay / name if overlay and (overlay / name).is_file() else fallback

    shutil.copyfile(override("system-prompt.md", prompt), profile / "AGENTS.md")
    shutil.copyfile(
        override("tool_shim.py", HERE / "shims/tool_shim.py"), root / "tool_shim.py"
    )
    # OpenCode normally picks AGENTS.md first, skipping CLAUDE.md.
    if not (root / "repo/CLAUDE.md").is_symlink():
        if engine == "codex":
            with (profile / "AGENTS.md").open("a") as output:
                output.write("\n" + (root / "repo/CLAUDE.md").read_text())
        (profile / "opencode.json").write_text(
            json.dumps({"instructions": ["CLAUDE.md"]})
        )


def outcome(transcript, rc):
    final = []
    completed = False
    for line in transcript.read_text(errors="replace").splitlines():
        event = json.loads(line)
        part = event.get("part", {})
        if event["type"] in {"turn.failed", "error"}:
            return "", str(event.get("error", "runner error"))[:300]
        if (
            event["type"] == "item.completed"
            and event["item"]["type"] == "agent_message"
            and event["item"].get("phase") != "commentary"
        ):
            final = [event["item"]["text"]]
        if event["type"] == "turn.completed":
            completed = True
        if event["type"] == "step_start":
            completed = False
            final.clear()
        if event["type"] == "text":
            final.append(part["text"])
        if event["type"] == "step_finish":
            completed = part.get("reason") == "stop"
    response = "\n".join(final).strip()
    if rc or not response or not completed:
        return response, f"runner exited {rc} without a successful final step"
    return response, None


def case_files(case):
    fixtures = {
        dest: (HERE / "fixtures" / name).read_text()
        for dest, name in case.get("fixtures", {}).items()
    }
    return {**fixtures, **case.get("extra_files", {})}


def run_case(case, root, args):
    repo = root / "repo"
    root.mkdir()
    tree = snapshot(repo, args.overlay, case_files(case), args.source_ref)
    profile(root, args.overlay, args.system_prompt, args.runner)
    before = files(repo)
    (root / "case.json").write_text(json.dumps(case, indent=2) + "\n")
    started = time.monotonic()
    transcript = root / "transcript.jsonl"
    try:
        rc = run_agent(root, case, args.model, args.timeout, args.runner)
        response, error = outcome(transcript, rc)
    except subprocess.TimeoutExpired:
        rc, response, error = 124, "", f"timeout after {args.timeout}s"
    (root / "final_message.txt").write_text(response)
    for path in repo.rglob("*"):
        if path.is_symlink() and not (
            path == repo / "CLAUDE.md" and str(path.readlink()) == "AGENTS.md"
        ):
            raise ValueError(f"unexpected symlink {path.relative_to(repo)}")
    diff = changes(repo, before)
    (root / "changes.diff").write_text("".join(diff.values()))
    checks = (
        []
        if error
        else [
            evaluate_check(
                check, repo, root / "shim-trace.jsonl", transcript, response, diff
            )
            for check in case["checks"]
        ]
    )
    result = {
        "id": case["id"],
        "tree": tree,
        "profile": hashlib.sha256(
            (root / "profile/AGENTS.md").read_bytes()
            + (root / "tool_shim.py").read_bytes()
        ).hexdigest(),
        "passed": bool(checks) and all(c["passed"] for c in checks),
        "error": error,
        "exit_code": rc,
        "elapsed_s": round(time.monotonic() - started, 2),
        "checks": checks,
    }
    (root / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runner", choices=["opencode", "codex"], default="opencode")
    parser.add_argument("--model")
    parser.add_argument("--cases", nargs="+", default=[""], help="Case prefixes")
    parser.add_argument("--parallel", type=int, default=4)
    parser.add_argument("--timeout", type=int, default=180)
    parser.add_argument("--tag", default="run")
    parser.add_argument("--overlay", type=Path)
    parser.add_argument(
        "--source-ref", help="Use a Git revision instead of working files"
    )
    parser.add_argument(
        "--system-prompt", type=Path, default=HERE / "profile/system-prompt.md"
    )
    args = parser.parse_args()
    args.model = args.model or (
        "gpt-6.3-astra" if args.runner == "codex" else DEFAULT_MODEL
    )
    if not re.fullmatch(r"[a-zA-Z0-9_.-]+", args.tag):
        parser.error("invalid tag")
    if args.parallel < 1 or args.timeout < 1:
        parser.error("parallel and timeout must be positive")
    if args.overlay and not args.overlay.is_dir():
        parser.error("overlay directory missing")
    if args.source_ref:
        args.source_ref = git(
            ROOT,
            "rev-parse",
            "--verify",
            "--end-of-options",
            args.source_ref + "^{commit}",
        )
    paths = sorted((HERE / "cases").glob("*/case.json"))
    for prefix in args.cases:
        if not any(p.parent.name.startswith(prefix) for p in paths):
            parser.error(f"no case matching {prefix!r}")
    selected = [p for p in paths if p.parent.name.startswith(tuple(args.cases))]
    cases = [json.loads(p.read_text()) for p in selected]
    for case, path in zip(cases, selected):
        if case["id"] != path.parent.name or not case["checks"]:
            parser.error(f"invalid case {path}")
    name = datetime.now(UTC).strftime("%Y%m%dT%H%M%S.%fZ-") + args.tag
    run = HERE / ".runs" / name
    run.mkdir(mode=0o700, parents=True)
    report = HERE / "results" / f"{name}.json"
    report.parent.mkdir(exist_ok=True)
    suite = hashlib.sha256(
        b"".join(
            p.read_bytes()
            for p in [
                *selected,
                *(
                    HERE / "fixtures" / f
                    for c in cases
                    for f in c.get("fixtures", {}).values()
                ),
                HERE / "graders.py",
                HERE / "sandbox.py",
                HERE / "run.py",
            ]
        )
    ).hexdigest()
    runner = subprocess.check_output([args.runner, "--version"], text=True).strip()
    results = []
    print(f"Running {len(cases)} cases with {args.model} in {run}", flush=True)
    with ThreadPoolExecutor(args.parallel) as pool:
        futures = {
            pool.submit(run_case, c, run / c["id"], args): c["id"] for c in cases
        }
        for f in as_completed(futures):
            try:
                result = f.result()
            # A broken fixture must not discard other cases' completed results.
            except Exception as exc:  # noqa: BLE001
                result = {
                    "id": futures[f],
                    "error": repr(exc),
                    "passed": False,
                    "checks": [],
                }
            results.append(result)
            failed = [c["id"] for c in result["checks"] if not c["passed"]]
            print(result["id"], result["error"] or failed or "PASS", flush=True)
    results.sort(key=lambda r: r["id"])
    passed = sum(r["passed"] for r in results)
    errors = sum(bool(r["error"]) for r in results)
    data = {
        "run_id": name,
        "model": args.model,
        "runner": runner,
        "revision": args.source_ref or git(ROOT, "rev-parse", "HEAD"),
        "suite": suite,
        "timeout": args.timeout,
        "parallel": args.parallel,
        "cases_passed": passed,
        "cases_total": len(results),
        "cases_scored": len(results) - errors,
        "checks_passed": sum(c["passed"] for r in results for c in r["checks"]),
        "checks_total": sum(len(r["checks"]) for r in results),
        "errors": errors,
        "results": results,
    }
    report.write_text(json.dumps(data, indent=2) + "\n")
    print(
        f"{passed}/{len(results) - errors} completed cases passed, {errors} errors. {report}"
    )
    return 2 if errors else int(passed < len(results))


if __name__ == "__main__":
    raise SystemExit(main())
