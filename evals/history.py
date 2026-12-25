"""Count recurring symptoms in local Nix project history without exporting messages."""

import json
import re
import sqlite3
from collections import Counter
from pathlib import Path

HOME = Path.home()
# Match diagnostic lines, not documentation or grep hits containing keywords.
ERRORS = {
    "missing_cli": r"^(?:[^\n]{0,140}: )?[\w.,+-]+: (?:command )?not found\s*$|^fish: Unknown command:",
    "wrong_arch": r"cannot execute binary file: Exec format error|a '[^']+-linux' with features .* is required to build",
    "source_missing": r"path '/nix/store/[^/]+-source/(?:modules|secrets|\.agents)/[^']+' (?:does not exist|is not tracked)|is not tracked by Git",
    "sudo_prompt": r"^sudo: a (?:password|terminal) is required",
    "nh_token": r"GitHub token not found; set GH_TOKEN",
    "nh_limit": r"unexpected argument '(?:-l|--limit)'[\s\S]{0,450}Usage: nh search (?:issues|prs)",
    "direnv": r"^direnv: error .*\.envrc is blocked",
    "recursion": r"error: infinite recursion encountered",
    "attr_missing": r"error: attribute '[^']+' missing",
    "lock": r"error: .*requires lock file changes|error: .*lock file .*is not allowed",
    "docs_metadata": r"missing YAML frontmatter|frontmatter is not valid YAML|missing or empty frontmatter field",
}
REVIEWS = {
    "comments": r"(?:drop|remove|rm|redundant|useless|delete|unneeded|unnecessary|cut|kill).{0,45}\bcomments?\b|\bcomments?\b.{0,45}(?:drop|remove|not needed|redundant|useless)",
    "duplication": r"hardcod|duplicat|redundant|boilerplate|overkill|why all this",
    "docs": r"docs?\b|\.md\b",
    "watcher": r"watch(?:er|[- ]upstream)",
    "sops": r"sops",
}
PATTERNS = {k: re.compile(v, re.IGNORECASE | re.MULTILINE) for k, v in ERRORS.items()}
PROJECT = re.compile(r"/(?:Projects/nix|\.t3/worktrees/nix)(?:/|$)")


def belongs(path):
    return PROJECT.search(path or "") and "/evals/.runs/" not in path


def tally(sessions):
    counts = Counter()
    for outputs in sessions:
        hits = set()
        for output in outputs:
            for key, pattern in PATTERNS.items():
                if key not in hits and pattern.search(output):
                    hits.add(key)
        counts.update(hits)
        counts["sessions"] += 1
    return dict(sorted(counts.items()))


def t3(db):
    ids = [
        row[0]
        for row in db.execute("""
        SELECT thread_id FROM orchestration_v2_projection_threads t
        JOIN projection_projects p USING(project_id)
        WHERE p.title='nix' AND t.deleted_at IS NULL
    """)
    ]

    def failures(tid):
        for (raw,) in db.execute(
            """
            SELECT payload_json FROM orchestration_v2_projection_turn_items
            WHERE thread_id=? AND type='command_execution' AND status='failed'
        """,
            (tid,),
        ):
            yield str(json.loads(raw).get("output") or "")

    reviews = Counter()
    for tid in ids:
        hits = set()
        for (raw,) in db.execute(
            """
            SELECT payload_json FROM orchestration_v2_projection_messages
            WHERE thread_id=? AND role='user' AND payload_json LIKE '%review-comment%'
        """,
            (tid,),
        ):
            msg = json.loads(raw)
            if msg.get("createdBy") in (None, "", "user"):
                text = msg.get("text") or ""
                hits.update(
                    k
                    for k, pat in REVIEWS.items()
                    if re.search(pat, text, re.IGNORECASE)
                )
        reviews.update(hits)
    return tally(failures(tid) for tid in ids), dict(sorted(reviews.items()))


def opencode(db):
    # During a migration, either table can contain sessions missing from the other.
    by_session = {}
    for sessions, parts in (("session_v2", "session_part"), ("session", "part")):
        if not db.execute(
            "SELECT 1 FROM sqlite_master WHERE name=?", (sessions,)
        ).fetchone():
            continue
        for sid, path in db.execute(f"SELECT id, directory FROM {sessions}"):
            if belongs(path):
                by_session.setdefault(sid, []).append(parts)

    def failures(sid, parts):
        for (raw,) in db.execute(
            f"SELECT data FROM {parts} WHERE session_id=? AND data LIKE '%\"tool\"%'",
            (sid,),
        ):
            item = json.loads(raw)
            state = item.get("state") or {}
            if item.get("tool", item.get("name")) in ("bash", "shell") and (
                state.get("metadata") or {}
            ).get("exit"):
                if parts == "session_part":
                    yield "\n".join(
                        part.get("text", "")
                        for part in state.get("content", [])
                        if isinstance(part, dict)
                    )
                else:
                    yield str(state.get("output") or "")

    return tally(
        (output for table in tables for output in failures(sid, table))
        for sid, tables in by_session.items()
    )


def codex(root):
    def outputs(f):
        for line in f:
            if 'call_output"' not in line:
                continue
            try:
                item = json.loads(line).get("payload", {})
            except ValueError:
                continue
            if item.get("type") not in (
                "function_call_output",
                "custom_tool_call_output",
            ):
                continue
            output = item.get("output")
            if isinstance(output, list):
                output = "\n".join(
                    i.get("text", "") for i in output if isinstance(i, dict)
                )
            if isinstance(output, str):
                yield output.replace("\\n", "\n")

    def sessions():
        for folder in ("sessions", "archived_sessions"):
            for path in (root / folder).rglob("rollout-*.jsonl"):
                with path.open(errors="replace") as f:
                    line = f.readline()
                    if line and belongs(json.loads(line).get("payload", {}).get("cwd")):
                        yield outputs(f)

    return tally(sessions())


if __name__ == "__main__":
    for source, filepath, reader in [
        ("t3", ".t3/userdata/statev2.sqlite", t3),
        ("opencode-stable", ".local/share/opencode/opencode-stable.db", opencode),
        ("opencode", ".local/share/opencode/opencode.db", opencode),
    ]:
        path = HOME / filepath
        if path.is_file():
            with sqlite3.connect(f"file:{path}?mode=ro", uri=True) as db:
                print(source, json.dumps(reader(db)), flush=True)
    print("codex", json.dumps(codex(HOME / ".config/codex")))
