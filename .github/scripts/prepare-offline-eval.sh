#!/usr/bin/env bash
set -euo pipefail

cache=${1:?cache directory argument is required}
if [[ -f $cache/nix-cache-info ]]; then
  nix copy --all --from "file://$cache"
fi

if ! archive=$(nix flake archive --no-update-lock-file --json); then
  # GitHub's API tarball endpoint can rate-limit Actions runners.
  jq -r '
    .nodes[].locked
    | select(.type == "github" and (.host // "github.com") == "github.com" and .rev and .narHash)
    | [(.name // "source"), .narHash, "https://codeload.github.com/\(.owner)/\(.repo)/tar.gz/\(.rev)"]
    | @tsv
  ' flake.lock | while IFS=$'\t' read -r name nar_hash url; do
    nix store prefetch-file --unpack --name "$name" --expected-hash "$nar_hash" "$url"
  done
  archive=$(nix flake archive --no-update-lock-file --json)
fi

if [[ ! -f $cache/nix-cache-info ]]; then
  jq -r '.inputs | .. | objects | .path | strings' <<< "$archive" |
    sort -u | xargs -r nix copy --to "file://$cache?compression=zstd"
fi
# Stylix reads this package's theme YAML during evaluation.
nix build --no-update-lock-file --no-link --inputs-from . nixpkgs#base16-schemes
