#!/usr/bin/env bash
# Replay both instruction profiles against the same pre-eval repository.
set -euo pipefail
cd "$(dirname "$0")/.."
base=02733bfc63db7f77d3c85c6d7bce58cc4ded39e5
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir "$tmp/before" "$tmp/after"
cp .gitignore "$tmp/before/"
cp .gitignore AGENTS.md "$tmp/after/"
cp -r .agents "$tmp/after/"
if [[ -f CLAUDE.md ]]; then cp CLAUDE.md "$tmp/after/"; fi
cp evals/profile/original-system-prompt.md "$tmp/before/system-prompt.md"
cp evals/profile/system-prompt.md "$tmp/after/system-prompt.md"

tag="replay-${tmp##*.}"
for side in before after; do
  python3 evals/run.py --source-ref "$base" --runner codex --parallel 3 --timeout 200 \
    --overlay "$tmp/$side" --tag "$tag-$side" "$@" || {
      status=$?
      if (( status != 1 )); then exit "$status"; fi
    }
done
python3 evals/compare.py --before evals/results/*-"$tag-before.json" --after evals/results/*-"$tag-after.json"
