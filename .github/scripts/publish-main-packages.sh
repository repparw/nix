#!/usr/bin/env bash
set -euo pipefail

: "${CACHIX_AUTH_TOKEN:?Publishing requires a cache-scoped write token}"
# Fail rather than silently skipping publication without a results manifest.
test -s ci-logs/packages.json
jq -r '.results[] |
  select(.success and (.type == "BUILD" or (.type == "EVAL" and .cacheStatus == "local"))) |
  .outputs[]' ci-logs/packages.json | sort -u > ci-logs/package-outputs
mapfile -t outputs < ci-logs/package-outputs
safe=()
inspect() {
  local closure path
  closure=$(nix-store --query --requisites "$@")
  if [[ ! "$closure" =~ \.sops\.ya?ml($'\n'|$) ]]; then
    safe+=("$@")
  elif (( $# == 1 )); then
    printf 'Skipping vault-containing package closure: %s\n' "$1" >&2
  else
    # Only mixed batches need individual attribution.
    for path in "$@"; do
      inspect "$path"
    done
  fi
}

if (( ${#outputs[@]} )); then
  inspect "${outputs[@]}"
fi
if (( ${#safe[@]} )); then
  nix shell .#cachix --no-update-lock-file --command cachix push repparw "${safe[@]}"
fi
