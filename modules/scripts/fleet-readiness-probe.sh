# shellcheck shell=bash
usage="usage: fleet-readiness-probe [--state DIR] [--watcher moonshine-pr227-runtime]"

state="${FLEET_UPDATE_STATE:-/var/lib/auto-update}"
alpha="@FLEET_ALPHA_ADDRESS@"
deploy_key="${FLEET_DEPLOY_KEY:-/home/repparw/.ssh/id_ed25519}"
selected="all"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --state)
      [ "$#" -ge 2 ] || { echo "$usage" >&2; exit 2; }
      state="$2"
      shift
      ;;
    --watcher)
      [ "$#" -ge 2 ] || { echo "$usage" >&2; exit 2; }
      selected="$2"
      shift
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
  shift
done

case "$selected" in
  all | moonshine-pr227-runtime) ;;
  *) echo "$usage" >&2; exit 2 ;;
esac

mkdir -p "$state/readiness" "$state/readiness-events" || exit 1
chmod 0700 "$state/readiness" "$state/readiness-events" 2>/dev/null || true

exec 8>"$state/readiness/.probe.lock"
if ! flock -n 8; then
  echo "another readiness probe owns the lock; skipping"
  exit 0
fi

moonshine_status() {
  local runtime persistent root active exe generated generated_binary active_service
  runtime=$(jq -r '.runtime_override // ""' <<<"$1")
  persistent=$(jq -r '.persistent_override // ""' <<<"$1")
  root=$(jq -r '.candidate_root // ""' <<<"$1")
  active=$(jq -r '.stream_active // ""' <<<"$1")
  exe=$(jq -r '.running_exe // ""' <<<"$1")
  generated=$(jq -r '.generated_exe // ""' <<<"$1")
  generated_binary=$(jq -r '.generated_binary // ""' <<<"$1")
  active_service=$(jq -r '.service_active // ""' <<<"$1")
  if [ "$runtime" = "false" ] && [ "$persistent" = "false" ] && [ "$root" = "false" ] \
    && [ "$active_service" = "true" ] && [[ "$exe" == /nix/store/* ]] \
    && [ "$generated_binary" = "$exe" ]; then
    printf 'ready\tAlpha Moonshine runtime matches its generated unit; external PR227 overrides absent (moonshine %s)\n' "$exe"
    return 0
  fi
  printf 'waiting\tPR227 runtime not verified (runtime=%s persistent=%s root=%s stream_active=%s service_active=%s exe=%s expected=%s)\n' \
    "${runtime:-unknown}" "${persistent:-unknown}" "${root:-unknown}" "${active:-unknown}" \
    "${active_service:-unknown}" "${exe:-unknown}" "${generated_binary:-${generated:-unknown}}"
}

collect() {
  local raw line key value evidence
  raw=$(timeout 30 ssh -i "$deploy_key" -o BatchMode=yes -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
    "root@$alpha" bash -s <<'REMOTE'
[ -e /run/systemd/system/moonshine.service.d/91-pr227-test.conf ] && runtime=true || runtime=false
[ -e /etc/systemd/system.control/moonshine.service.d/91-pr227-test.conf ] && persistent=true || persistent=false
[ -e /nix/var/nix/gcroots/moonshine-pr227-persistent ] && root=true || root=false
if systemd-inhibit --list --json=short 2>/dev/null | grep -q '"who":"Moonshine"'; then
  active=true
else
  active=false
fi
exe=""
pid=$(systemctl show moonshine.service -p MainPID --value 2>/dev/null || true)
if [ -n "$pid" ] && [ "$pid" != 0 ]; then
  exe=$(readlink "/proc/$pid/exe" 2>/dev/null || true)
fi
printf 'runtime_override=%s\n' "$runtime"
printf 'persistent_override=%s\n' "$persistent"
printf 'candidate_root=%s\n' "$root"
printf 'stream_active=%s\n' "$active"
generated=""
generated_binary=""
config_exec=$(systemctl show moonshine.service -p ExecStart --value 2>/dev/null || true)
if [[ "$config_exec" =~ path=([^\ ;]+) ]]; then
  generated=$(readlink -f "${BASH_REMATCH[1]}" 2>/dev/null || true)
fi
if [ -n "$generated" ] && [ -r "$generated" ] && grep -q '^exec /nix/store/' "$generated" 2>/dev/null; then
  generated_binary=$(sed -n 's|^exec \(/nix/store/[^ ]*/bin/moonshine\)\([ ].*\)\?$|\1|p' "$generated" | head -n1)
fi
[ -n "$generated_binary" ] || generated_binary=$generated
systemctl is-active --quiet moonshine.service && service_active=true || service_active=false
printf 'running_exe=%s\n' "$exe"
printf 'generated_exe=%s\n' "$generated"
printf 'generated_binary=%s\n' "$generated_binary"
printf 'service_active=%s\n' "$service_active"
REMOTE
) || return 1
  evidence="{}"
  while IFS= read -r line; do
    case "$line" in
      *=*) ;;
      *) continue ;;
    esac
    key=${line%%=*}
    value=${line#*=}
    evidence=$(jq -c --arg k "$key" --arg v "$value" '. + {($k): $v}' <<<"$evidence") || return 1
  done <<<"$raw"
  printf '%s\n' "$evidence"
}

record_transition() {
  local watcher="$1" status="$2" detail="$3" evidence="$4"
  local last_file="$state/readiness/last-$watcher.json"
  local previous previous_since timestamp event_id tmp message event
  previous=$(jq -r '.status // ""' "$last_file" 2>/dev/null || echo "")
  previous_since=$(jq -r '.since_us // 0' "$last_file" 2>/dev/null || echo 0)
  [ "$status" = "$previous" ] && return 0
  timestamp=$(date +%s%6N)
  event_id=$(jq -jrn --arg w "$watcher" --arg s "$status" --arg d "$detail" --arg prev "$previous_since" \
    '([$w, $s, $d, $prev] | join("\u0000"))' | sha256sum | cut -d' ' -f1)
  if [ "$status" = "ready" ]; then
    message=$(printf ':white_check_mark: readiness %s: ready — %s' "$watcher" "$detail")
  else
    message=$(printf ':hourglass: readiness %s: %s — %s' "$watcher" "$status" "$detail")
  fi
  event=$(jq -cn \
    --arg watcher "$watcher" \
    --arg status "$status" \
    --arg detail "$detail" \
    --argjson evidence "$evidence" \
    --argjson timestamp_us "$timestamp" \
    --arg event_id "$event_id" \
    --arg message "$message" \
    '{schema_version: 1, kind: "readiness", watcher: $watcher, status: $status,
      detail: $detail, evidence: $evidence, timestamp_us: $timestamp_us,
      event_id: $event_id, message: $message}')
  tmp="$state/readiness-events/.enqueue-$$-$timestamp"
  umask 077
  printf '%s\n' "$event" > "$tmp"
  sync -f "$tmp" 2>/dev/null || true
  if ln "$tmp" "$state/readiness-events/$event_id.json" 2>/dev/null; then
    echo "enqueued: $watcher $status"
  else
    echo "event already queued: $watcher $status ($event_id)"
  fi
  rm -f "$tmp"
  sync -f "$state/readiness-events" 2>/dev/null || true
  jq -cn --arg status "$status" --arg detail "$detail" --argjson since_us "$timestamp" \
    '{status: $status, detail: $detail, since_us: $since_us}' > "$last_file.tmp"
  mv "$last_file.tmp" "$last_file"
}

run_watcher() {
  local watcher="$1" evidence status detail
  if ! evidence=$(collect); then
    echo "unavailable: cannot collect $watcher evidence from $alpha" >&2
    return 0
  fi
  IFS=$'\t' read -r status detail <<<"$(moonshine_status "$evidence")"
  record_transition "$watcher" "$status" "$detail" "$evidence"
}

run_watcher moonshine-pr227-runtime
