#!/usr/bin/env bash
set -euo pipefail

nix run --no-write-lock-file .#write-flake
# Leave unrelated CI failures and lock-only changes alone.
if git diff --quiet HEAD -- flake.nix; then
  exit 0
fi

nix flake lock
nix build --no-update-lock-file --no-link --print-build-logs .#checks.x86_64-linux.check-flake-file
for file in flake.nix flake.lock; do
  [[ -f "$file" && -s "$file" && ! -L "$file" ]]
done
{
  echo "flake=$(base64 -w0 flake.nix)"
  echo "lock=$(base64 -w0 flake.lock)"
} >> "$GITHUB_OUTPUT"
