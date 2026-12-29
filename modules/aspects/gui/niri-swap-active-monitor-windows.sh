# shellcheck shell=bash

plan="$(niri msg --json workspaces | jq -r '
    map(select(.is_active and (.output | type == "string" and length > 0))) | sort_by(.output)
    | map(select(.is_focused)) as $focused
    | select(($focused | length) == 1 and (unique_by(.output) | length) == length)
    | $focused[0] as $here
    | first(.[] | select(.output != $here.output)) as $other
    | select($other.active_window_id != null)
    | [$here.output, $other.output, $other.active_window_id, ($here.active_window_id // "-")] | @tsv
')"
[ -n "$plan" ] || exit 0

IFS=$'\t' read -r here other incoming outgoing <<< "$plan"
niri msg action move-window-to-monitor --id "$incoming" "$here"
if [ "$outgoing" != "-" ]; then
    niri msg action move-window-to-monitor --id "$outgoing" "$other"
fi
niri msg action focus-window --id "$incoming"
