# shellcheck shell=bash
# Owns the dedicated YouTube Helium --app window. Always launches with
# --app=https://www.youtube.com so its Wayland app-id stays
# chrome-www.youtube.com__-Default (niri rule + ndrop matching), and
# navigates later watch URLs in place over CDP (--remote-debugging-port=0).
set -euo pipefail

profile_dir="${XDG_CONFIG_HOME:-$HOME/.config}/helium-youtube"
home_url="https://www.youtube.com"
app_id="chrome-www.youtube.com__-Default"

if [[ "${1:-}" == "--setup" ]]; then
  exec helium --user-data-dir="$profile_dir" chrome://extensions
fi

url=""
for arg in "$@"; do
  case "$arg" in
    --app=*) url="${arg#--app=}" ;;
    -*) ;;
    *) url="$arg" ;;
  esac
done

is_youtube_host() {
  local candidate="$1" allowed
  local -a hosts
  read -r -a hosts <<<"${HELIUM_YOUTUBE_HOSTS:?HELIUM_YOUTUBE_HOSTS must be set}"
  for allowed in "${hosts[@]}"; do
    [[ "$candidate" == "$allowed" ]] && return 0
  done
  return 1
}

if [[ -n "$url" ]]; then
  host=""
  if [[ "$url" =~ ^https?://([^/?#]+) ]]; then
    host="${BASH_REMATCH[1]}"
  fi
  host="${host##*@}"
  host="${host%%:*}"
  host="${host,,}"
  if ! is_youtube_host "$host"; then
    printf 'helium-youtube: refusing non-YouTube URL: %s\n' "$url" >&2
    exit 2
  fi
fi

get_ws_url() {
  local port
  [[ -r "$profile_dir/DevToolsActivePort" ]] || return 1
  read -r port <"$profile_dir/DevToolsActivePort" || return 1
  [[ "$port" =~ ^[0-9]+$ ]] || return 1
  curl -fsS --max-time 1 "http://127.0.0.1:$port/json/list" 2>/dev/null \
    | jq -re '(map(select(.type == "page" and (.url | contains("youtube.com"))))[0] // map(select(.type == "page"))[0]).webSocketDebuggerUrl // empty' 2>/dev/null
}

focus_window() {
  ndrop -F -c "$app_id" true >/dev/null 2>&1 || true
}

navigate() {
  local ws="$1" target="$2" payload reply
  payload=$(jq -nc --arg url "$target" '{id: 1, method: "Page.navigate", params: {url: $url}}')
  reply=$(printf '%s\n' "$payload" | websocat -1 --text --no-close "$ws" 2>/dev/null) || return 1
  [[ -n "$reply" ]] || return 1
  jq -e '(.error == null) and (.result.errorText == null)' <<<"$reply" >/dev/null 2>&1
}

if ws=$(get_ws_url); then
  if [[ -z "$url" ]]; then
    focus_window
    exit 0
  fi
  if navigate "$ws" "$url"; then
    focus_window
    exit 0
  fi
  echo "helium-youtube: navigation failed" >&2
  exit 3
fi

# When cold-starting without an explicit URL (e.g. Mod+Y), resume
# the last YouTube URL from Chromium's History DB before launching
# (since launching --app=home_url records a fresh visit to home).
# Strip any stale t= query param so YouTube resumes from account
# watch progress instead of rewinding to an older timestamp.
if [[ -z "$url" && -r "$profile_dir/Default/History" ]]; then
  url=$(sqlite3 -readonly "$profile_dir/Default/History" \
    "SELECT url FROM urls
     WHERE (url LIKE 'https://www.youtube.com/%' OR url LIKE 'https://m.youtube.com/%' OR url LIKE 'https://youtube.com/%')
       AND url NOT LIKE 'https://www.youtube.com/signin%'
       AND url NOT LIKE 'https://www.youtube.com/logout%'
     ORDER BY last_visit_time DESC LIMIT 1;" 2>/dev/null || true)
  if [[ -n "$url" ]]; then
    url=$(jq -rn --arg u "$url" '$u | sub("&t=[^&#]*"; "") | sub("\\?t=[^&#]*&"; "?") | sub("\\?t=[^&#]*(?=#|$)"; "")')
  fi
fi

rm -f "$profile_dir/DevToolsActivePort"
nohup helium --user-data-dir="$profile_dir" --app="$home_url" --remote-debugging-port=0 >/dev/null 2>&1 &

if [[ -z "$url" || "${url%/}" == "$home_url" ]]; then
  exit 0
fi

poll_attempts="${HELIUM_YOUTUBE_POLL_ATTEMPTS:-60}"
poll_interval="${HELIUM_YOUTUBE_POLL_INTERVAL:-0.25}"
for ((attempt = 0; attempt < poll_attempts; attempt++)); do
  if ws=$(get_ws_url) && navigate "$ws" "$url"; then
    focus_window
    exit 0
  fi
  sleep "$poll_interval"
done

echo "helium-youtube: timed out waiting for YouTube window" >&2
exit 3
