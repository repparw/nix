# shellcheck shell=bash
usage="usage: fleet-reboot-required [--booted DIR] [--staged DIR]"

booted=/run/booted-system
staged=/nix/var/nix/profiles/system

while [ "$#" -gt 0 ]; do
  case "$1" in
    --booted)
      [ "$#" -ge 2 ] || { echo "$usage" >&2; exit 2; }
      booted="$2"
      shift 2
      ;;
    --staged)
      [ "$#" -ge 2 ] || { echo "$usage" >&2; exit 2; }
      staged="$2"
      shift 2
      ;;
    -h | --help)
      echo "$usage"
      exit 0
      ;;
    *)
      echo "$usage" >&2
      exit 2
      ;;
  esac
done

for root in "$booted" "$staged"; do
  for name in initrd kernel kernel-modules; do
    if [ ! -e "$root/$name" ]; then
      echo "fleet-reboot-required: missing $root/$name" >&2
      exit 2
    fi
  done
done

for name in initrd kernel kernel-modules; do
  if [ "$(readlink -f "$booted/$name")" != "$(readlink -f "$staged/$name")" ]; then
    exit 0
  fi
done
exit 1
