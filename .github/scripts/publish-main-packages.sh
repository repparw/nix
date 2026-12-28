#!/usr/bin/env bash
set -euo pipefail

: "${CACHIX_AUTH_TOKEN:?Publishing requires a cache-scoped write token}"
# Nix canonicalizes its arguments. Require store roots so exact set subtraction
# cannot miss a blocked output supplied as a symlink or subpath.
export LC_ALL=C
test -s ci-logs/packages.json
jq -r '.results[] |
  select(.success and (.type == "BUILD" or (.type == "EVAL" and .cacheStatus == "local"))) |
  .outputs[] |
  if test("^/nix/store/[a-zA-Z0-9+._?=-]+\\z") then . else error("invalid store root") end' \
  ci-logs/packages.json | sort -u > ci-logs/package-outputs
mapfile -t outputs < ci-logs/package-outputs
(( ${#outputs[@]} )) || exit 0

# Some Nix versions silently omit missing query roots even on success.
# Both closure directions include their roots. Track only those while streaming.
require_roots() {
  awk '
    FILENAME != "-" { missing[$0] = 1; next }
    { delete missing[$0]; print }
    END {
      if (length(missing)) {
        print "Incomplete closure: missing query roots" > "/dev/stderr"
        exit 1
      }
    }
  ' "$1" -
}

# Exclude every output that transitively references a vault. Keep the store's
# reverse closure out of the uploaded build logs.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
nix-store --query --requisites "${outputs[@]}" |
  require_roots ci-logs/package-outputs |
  awk '/\.sops\.ya?ml$/' > "$tmp/vaults"
if [[ -s "$tmp/vaults" ]]; then
  mapfile -t vaults < "$tmp/vaults"
  nix-store --query --referrers-closure "${vaults[@]}" |
    require_roots "$tmp/vaults" |
    sort -u > "$tmp/blocked"
  comm -12 ci-logs/package-outputs "$tmp/blocked" | sed 's|^|Skipping vault-containing package closure: |' >&2
  comm -23 ci-logs/package-outputs "$tmp/blocked" > "$tmp/safe"
  mapfile -t outputs < "$tmp/safe"
fi

if (( ${#outputs[@]} )); then
  nix shell .#cachix --no-update-lock-file --command cachix push repparw "${outputs[@]}"
fi
