# shellcheck shell=bash
current=$(systemctl list-units --state=failed --all --plain --no-legend --no-pager)
printf '%s\n' "$current" | awk 'NF {print $1}' | LC_ALL=C sort -u
