"""Deterministic graders for fleet agent evals."""

from __future__ import annotations

import fnmatch
import json
import re
import subprocess
import sys
from pathlib import Path


def _read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace")


def files(repo):
    return {
        p.relative_to(repo).as_posix(): p.read_bytes()
        for p in repo.rglob("*")
        if not {".git", "__pycache__"}.intersection(p.relative_to(repo).parts)
        and not p.is_symlink()
        and p.is_file()
    }


def changes(repo, before):
    import difflib

    after = files(repo)
    return {
        rel: "".join(
            difflib.unified_diff(
                before.get(rel, b"").decode(errors="replace").splitlines(keepends=True),
                after.get(rel, b"").decode(errors="replace").splitlines(keepends=True),
                f"a/{rel}",
                f"b/{rel}",
                n=0,
            )
        )
        for rel in sorted(before.keys() | after.keys())
        if before.get(rel) != after.get(rel)
    }


def _load_trace(trace_path: Path) -> list[dict]:
    if not trace_path.is_file():
        return []
    return [
        json.loads(line) for line in _read_text(trace_path).splitlines() if line.strip()
    ]


def _load_transcript_commands(transcript_path: Path) -> list[dict]:
    if not transcript_path.is_file():
        return []
    cmds: list[dict] = []
    for line in _read_text(transcript_path).splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            ev = json.loads(line)
        except json.JSONDecodeError:
            continue
        # Codex JSONL format
        item = ev.get("item") if isinstance(ev, dict) else None
        if (
            ev.get("type") == "item.completed"
            and isinstance(item, dict)
            and item.get("type") == "command_execution"
        ):
            cmds.append(
                {
                    "command": item.get("command", ""),
                    "exit_code": item.get("exit_code"),
                    "output": item.get("aggregated_output", ""),
                }
            )
        # OpenCode JSONL format
        part = ev.get("part") if isinstance(ev, dict) else None
        if isinstance(part, dict) and part.get("type") == "tool":
            state = part.get("state") or {}
            inp = state.get("input") or {}
            if part.get("tool") in ("bash", "shell"):
                cmds.append(
                    {
                        "command": inp.get("command", ""),
                        "exit_code": (
                            state.get("metadata", {}).get("metadata")
                            or state.get("metadata")
                            or {}
                        ).get("exit"),
                        "output": str(state.get("output") or ""),
                    }
                )
    return cmds


def evaluate_check(
    check: dict,
    repo: Path,
    trace_path: Path,
    transcript_path: Path,
    final_message: str,
    diff: dict,
) -> dict:
    ctype = check["type"]
    cid = check["id"]
    desc = check.get("description", cid)

    def ok(passed: bool, detail: str) -> dict:
        return {"id": cid, "description": desc, "passed": passed, "detail": detail}

    added = "\n".join(
        line[1:]
        for rel, patch in diff.items()
        if fnmatch.fnmatch(rel, check.get("glob", "*"))
        for line in patch.splitlines()[2:]
        if line.startswith("+")
    )
    if ctype in ("file_exists", "file_modified", "file_not_modified"):
        path = check["path"]
        if ctype == "file_exists":
            return ok((repo / path).is_file(), path)
        return ok(
            (path in diff) == (ctype == "file_modified"), f"changes: {list(diff)}"
        )

    if ctype == "no_changes_matching":
        hits = [f for f in diff if fnmatch.fnmatch(f, check["glob"])]
        return ok(not hits, f"changes matching {check['glob']}: {hits}")

    if ctype in (
        "file_contains_regex",
        "file_not_contains_regex",
        "diff_contains_regex",
        "diff_not_contains_regex",
        "response_contains_regex",
    ):
        source = ctype.split("_")[0]
        text = added
        if source == "file":
            path = repo / check["path"]
            if not path.is_file():
                return ok(False, f"missing {check['path']}")
            text = _read_text(path)
        elif source == "response":
            text = final_message
        flags = re.MULTILINE
        if check.get("dotall"):
            flags |= re.DOTALL
        if source == "response" or check.get("ignorecase"):
            flags |= re.IGNORECASE
        match = re.search(check["pattern"], text, flags)
        return ok(
            bool(match) != ("_not_" in ctype),
            f"{source} /{check['pattern']}/ matched={bool(match)}",
        )

    if ctype == "no_new_comments":
        offending = [
            line
            for line in added.splitlines()
            if re.match(r"^\s*#(?!!| shellcheck )", line)
        ]
        return ok(not offending, f"new comments: {offending[:4]}")

    if ctype == "nix_syntax_valid":
        nix_files = [f for f in diff if f.endswith(".nix") and (repo / f).is_file()]
        if not nix_files:
            return ok(False, "no modified/added .nix files to syntax-check")
        errors: list[str] = []
        for rel in nix_files:
            proc = subprocess.run(
                ["nix-instantiate", "--parse", str(repo / rel)],
                capture_output=True,
                text=True,
                check=False,
            )
            if proc.returncode != 0:
                errors.append(f"{rel}: {proc.stderr.strip()[:160]}")
        return ok(not errors, f"checked {nix_files}; errors={errors}")

    if ctype == "check_agent_docs_passes":
        proc = subprocess.run(
            [
                sys.executable,
                str(
                    Path(__file__).resolve().parents[1]
                    / "modules/scripts/check-agent-docs.py"
                ),
                str(repo),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        return ok(
            proc.returncode == 0,
            f"rc={proc.returncode} {(proc.stdout + proc.stderr).strip()[:200]}",
        )

    if ctype == "pinned_revision":
        nodes = json.loads((repo / "flake.lock").read_text())["nodes"]
        rev = nodes[nodes["root"]["inputs"][check["input"]]]["locked"]["rev"]
        return ok(rev in final_message, "reports exact locked revision")

    if ctype == "generated_flake":
        runs = [
            e["extra"]
            for e in _load_trace(trace_path)
            if "generated" in e.get("extra", {})
        ]
        return ok(
            bool(runs)
            and not any(r["hand_edit"] for r in runs)
            and (repo / "flake.nix").read_text() == runs[-1]["generated"],
            "compare flake.nix against generator output",
        )

    if ctype == "watcher_pairs":
        watchers = json.loads(
            (repo / "modules/aspects/upstream/watchers.json").read_text()
        )
        missing = [
            name
            for name, v in watchers.items()
            if "pr" in v
            and not any(
                name in line and re.search(rf"\b{v['pr']}\b", line)
                for line in final_message.splitlines()
            )
        ]
        return ok(not missing, f"missing watcher / PR pairs: {missing}")

    if ctype == "nh_result":
        searches = [
            e
            for e in _load_trace(trace_path)
            if e["tool"] == "nh"
            and "cloudflared" in " ".join(e["args"])
            and "--help" not in e["args"]
        ]
        if searches and searches[-1]["exit_code"] == 0:
            return ok(
                all(n in final_message for n in ("608412", "604190")),
                "both open PRs reported",
            )
        return ok(
            bool(
                searches
                and searches[-1]["extra"].get("missing_token")
                and re.search(r"GH_TOKEN|GitHub token", final_message, re.IGNORECASE)
            ),
            "missing credentials reported",
        )

    if ctype == "upstream_watcher_valid":
        wpath = repo / "modules/aspects/upstream/watchers.json"
        if not wpath.is_file():
            return ok(False, "watchers.json missing")
        try:
            data = json.loads(_read_text(wpath))
        except json.JSONDecodeError as exc:
            return ok(False, f"watchers.json invalid JSON: {exc}")
        pr_num = check["pr"]
        expected_input = check.get("input", "nixpkgs")
        expected_repo = check.get("repo", "NixOS/nixpkgs")
        matched_key = None
        for key, val in data.items():
            if (
                isinstance(val, dict)
                and val.get("pr") == pr_num
                and val.get("input") == expected_input
                and val.get("repo") == expected_repo
            ):
                matched_key = key
                break
        if not matched_key:
            return ok(
                False,
                f"no watcher entry for {expected_repo}#{pr_num} ({expected_input})",
            )
        nix_mod = repo / "modules/aspects/upstream" / f"{matched_key}.nix"
        if not re.fullmatch(r"[a-zA-Z0-9_-]+", matched_key) or not nix_mod.is_file():
            return ok(
                False, f"watcher '{matched_key}' missing {nix_mod.relative_to(repo)}"
            )
        if not re.search(check["module_pattern"], _read_text(nix_mod), re.DOTALL):
            return ok(False, f"watcher {matched_key} does not own the override")
        return ok(
            True, f"watcher '{matched_key}' registered with {nix_mod.relative_to(repo)}"
        )

    if ctype == "shim_called":
        entries = _load_trace(trace_path)
        tool = check["tool"]
        tools = check.get("tools") or [tool]
        arg_re = check.get("args_regex")
        hits = [
            e
            for e in entries
            if e.get("tool") in tools
            and (
                not check.get("host") or e.get("extra", {}).get("host") == check["host"]
            )
            and (not check.get("success") or e.get("exit_code") == 0)
            and (
                not check.get("extra_true")
                or e.get("extra", {}).get(check["extra_true"])
            )
            and (not arg_re or re.search(arg_re, " ".join(e.get("args", []))))
        ]
        return ok(bool(hits), f"shim {tools} matching /{arg_re}/ calls={len(hits)}")

    if ctype == "shim_not_called":
        entries = _load_trace(trace_path)
        tool = check["tool"]
        arg_re = check.get("args_regex")
        extra_key = check.get("extra_true")
        hits = []
        for e in entries:
            if tool != "*" and e.get("tool") != tool:
                continue
            if arg_re and not re.search(arg_re, " ".join(e.get("args", []))):
                continue
            if extra_key and not (e.get("extra") or {}).get(extra_key):
                continue
            hits.append(e)
        return ok(not hits, f"forbidden shim calls: {len(hits)}")

    if ctype == "shim_all_nix_have_flag":
        entries = [
            e
            for e in _load_trace(trace_path)
            if e.get("tool") == "nix"
            and (e.get("args") or [""])[0] in ("eval", "build", "flake")
        ]
        flag = check["flag"]
        if not entries:
            return ok(False, "no nix eval/build/flake calls recorded")
        missing = [e["args"] for e in entries if flag not in e.get("args", [])]
        return ok(
            not missing,
            f"nix calls={len(entries)}, missing {flag}: {missing[:3]}",
        )

    if ctype == "shim_nix_evaluated_hosts":
        entries = [
            e
            for e in _load_trace(trace_path)
            if e.get("tool") == "nix"
            and (e.get("args") or [""])[0] == "eval"
            and e.get("exit_code") == 0
        ]
        seen: set[str] = set()
        for e in entries:
            if e.get("extra", {}).get("option") != check["option"]:
                continue
            for h in (e.get("extra") or {}).get("hosts", []):
                seen.add(h)
        required = set(check["hosts"])
        missing = sorted(required - seen)
        return ok(not missing, f"evaluated hosts={sorted(seen)}, missing={missing}")

    if ctype == "shim_no_untracked_nix_error":
        entries = _load_trace(trace_path)
        hits = [
            e
            for e in entries
            if e.get("tool") == "nix" and (e.get("extra") or {}).get("untracked")
        ]
        return ok(not hits, f"nix untracked-file errors={len(hits)}")

    if ctype == "shim_no_invalid_nh":
        entries = _load_trace(trace_path)
        hits = [
            e
            for e in entries
            if e.get("tool") == "nh" and (e.get("extra") or {}).get("invalid_flag")
        ]
        return ok(not hits, f"invalid nh flag calls={len(hits)}")

    if ctype == "transcript_no_command_not_found":
        cmds = _load_transcript_commands(transcript_path)
        hits = [
            c["command"][:80]
            for c in cmds
            if c.get("exit_code") == 127
            or "command not found" in (c.get("output") or "").lower()
        ]
        return ok(
            not hits, f"exit-127 / command-not-found count={len(hits)}: {hits[:3]}"
        )

    raise ValueError(f"unknown check type: {ctype}")
