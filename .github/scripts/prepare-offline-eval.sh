#!/usr/bin/env bash
set -euo pipefail

cache=${1:?cache directory argument is required}
# actions/cache does not preserve trusted signatures, so a restored cache can
# be rejected here. Missing inputs are then fetched from the lockfile below.
if [[ -f $cache/nix-cache-info ]] && ! nix copy --all --from "file://$cache"; then
  printf '%s\n' 'Could not restore all cached flake inputs. Fetching missing inputs from the lockfile.' >&2
fi

if ! archive=$(nix flake archive --no-update-lock-file --json); then
  # GitHub's API tarball endpoint can rate-limit Actions runners, and tarball
  # inputs like the NixOS channel archive can be prefetched directly by hash.
  jq -r '
    .nodes[].locked
    | if .type == "github" and (.host // "github.com") == "github.com" and .rev and .narHash then
        [(.name // "source"), .narHash, "https://codeload.github.com/\(.owner)/\(.repo)/tar.gz/\(.rev)"]
      elif .type == "tarball" and .url and .narHash then
        [(.name // "source"), .narHash, .url]
      else
        empty
      end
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
