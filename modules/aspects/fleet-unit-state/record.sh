# shellcheck shell=bash
unit="$1"
state_dir="${FLEET_UNIT_STATE_DIRECTORY:-/var/lib/fleet-unit-state}"
if [ "${SERVICE_RESULT:-}" = success ]; then
  mkdir -p "$state_dir/.success"
  temporary=$(mktemp "$state_dir/.success/.result.XXXXXX")
  date +%s > "$temporary"
  mv -f -- "$temporary" "$state_dir/.success/$unit"
fi
