# shellcheck shell=bash
state_dir="${FLEET_UNIT_STATE_DIRECTORY:-/var/lib/fleet-unit-state}"
if [ ! -d "$state_dir" ]; then
  exit 0
fi

is_tracked() {
  local candidate="$1"
  shift
  local unit prefix
  for unit in "$@"; do
    if [ "$candidate" = "$unit" ]; then
      return 0
    fi
    if [[ "$unit" == *@.service ]]; then
      prefix="${unit%.service}"
      if [[ "$candidate" == "${prefix}"*.service ]]; then
        return 0
      fi
    fi
  done
  return 1
}

prune_dir() {
  local dir="$1"
  shift
  if [ ! -d "$dir" ]; then
    return 0
  fi
  local path name
  while IFS= read -r -d '' path; do
    name="${path##*/}"
    if ! is_tracked "$name" "$@"; then
      rm -f -- "$path"
    fi
  done < <(find "$dir" -maxdepth 1 -type f ! -name '.*' -print0)
}

prune_dir "$state_dir" "$@"
prune_dir "$state_dir/.success" "$@"
