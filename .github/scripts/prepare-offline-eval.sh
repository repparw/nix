#!/usr/bin/env bash
set -euo pipefail

# GitHub rate-limited the API tarball and Git HTTPS endpoints in Actions.
# Seed Nix's content-addressed store from codeload using the locked source hash.
rev=$(jq -er '.nodes["cursor-plugins"].locked.rev' flake.lock)
nar_hash=$(jq -er '.nodes["cursor-plugins"].locked.narHash' flake.lock)
nix store prefetch-file --unpack --name source --expected-hash "$nar_hash" \
  "https://codeload.github.com/cursor/plugins/tar.gz/$rev"

nix flake archive --no-update-lock-file
# Stylix reads this package's theme YAML during evaluation.
nix build --no-update-lock-file --no-link --inputs-from . nixpkgs#base16-schemes
