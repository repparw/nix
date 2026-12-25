#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo 'Usage from the repository root: with-sources.sh FILE... -- eval|build .#TARGET [NIX_OPTIONS...]' >&2
  exit 2
}

sources=()
while (( $# )) && [[ $1 != -- ]]; do
  [[ $1 != /* && /$1/ != */../* && -f $1 ]] || usage
  sources+=("$1")
  shift
done
(( ${#sources[@]} && $# >= 3 )) || usage
[[ -f flake.nix && -z $(git rev-parse --show-prefix) && $3 == .#* ]] || usage
case $2 in
  eval) command=(nix eval) ;;
  build) command=(nix build --no-link) ;;
  *) usage ;;
esac

# Nix ignores GIT_INDEX_FILE. Stage a tree outside Git with just the requested additions.
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
git ls-files --cached -z > "$scratch/tracked"
mkdir "$scratch/flake"
while IFS= read -r -d '' path; do
  if [[ -f $path || -L $path ]]; then
    printf '%s\0' "$path"
  fi
done < "$scratch/tracked" | xargs -0 -r cp -P --parents -t "$scratch/flake" --
cp -P --parents -t "$scratch/flake" -- "${sources[@]}"
"${command[@]}" --no-update-lock-file "path:$scratch/flake${3#.}" "${@:4}"
