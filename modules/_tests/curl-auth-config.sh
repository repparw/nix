#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <discord-notify-script> <jellyfin-create-backup-script>" >&2
  exit 2
fi

discord_script="$1"
jellyfin_script="$2"

tmp_dir=$(mktemp -d)
trap 'rm -rf -- "$tmp_dir"' EXIT

stub_bin="$tmp_dir/bin"
mkdir -p "$stub_bin"

bash_bin="${TEST_BASH:-$(command -v bash)}"

# Strip writeShellApplication's leading PATH export so the stub curl in PATH is used.
prepare_script() {
  local src="$1"
  local dst="$2"
  {
    printf '#!%s\nset -euo pipefail\n' "$bash_bin"
    if grep -q '^export PATH=' "$src"; then
      sed '1,/^export PATH=/d' "$src"
    else
      cat "$src"
    fi
  } > "$dst"
  chmod +x "$dst"
}

discord_bin="$tmp_dir/discord-notify"
jellyfin_bin="$tmp_dir/jellyfin-create-backup"
prepare_script "$discord_script" "$discord_bin"
prepare_script "$jellyfin_script" "$jellyfin_bin"

CMDLINE_LOG="$tmp_dir/cmdline.log"
CONFIG_LOG="$tmp_dir/config.log"
: > "$CMDLINE_LOG"
: > "$CONFIG_LOG"
export CMDLINE_LOG CONFIG_LOG

{
  printf '#!%s\n' "$bash_bin"
  cat <<'STUB'
set -euo pipefail

tr '\0' '\n' < "/proc/$$/cmdline" >> "$CMDLINE_LOG"

method=""
config_file=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -X)
      method="${2:-}"
      shift 2
      ;;
    --config)
      config_file="${2:-}"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done

if [ -n "$config_file" ]; then
  cat "$config_file" >> "$CONFIG_LOG"
fi

case "${STUB_MODE:-}" in
  discord-post)
    printf '{"id":"msg-123"}\n200'
    ;;
  discord-delete)
    printf '204'
    ;;
  jellyfin-backup)
    if [ "$method" != "POST" ]; then
      echo "expected POST, got $method" >&2
      exit 1
    fi
    printf '{"Path":"/var/lib/jellyfin/data/backups/jellyfin-backup-20260101.zip"}\n'
    ;;
  *)
    echo "unexpected STUB_MODE: ${STUB_MODE:-}" >&2
    exit 1
    ;;
esac
STUB
} > "$stub_bin/curl"
chmod +x "$stub_bin/curl"

export PATH="$stub_bin:$PATH"

DISCORD_MARKER="INERT_DISCORD_TOKEN_MARKER_12345"
JELLYFIN_MARKER="INERT_JELLYFIN_KEY_MARKER_67890"

hermes_env="$tmp_dir/hermes-env"
printf 'DISCORD_BOT_TOKEN=%s\n' "$DISCORD_MARKER" > "$hermes_env"

# 1. discord-notify post
mid=$(DISCORD_ENV_FILE="$hermes_env" STUB_MODE=discord-post "$discord_bin" post "hello world")
if [ "$mid" != "msg-123" ]; then
  echo "expected msg-123 from discord-notify post, got: $mid" >&2
  exit 1
fi

# 2. discord-notify delete
DISCORD_ENV_FILE="$hermes_env" STUB_MODE=discord-delete "$discord_bin" delete "msg-123"

# 3. jellyfin-create-backup (with trailing newline in key file)
jellyfin_key_file="$tmp_dir/jellyfin-key"
printf '%s\n' "$JELLYFIN_MARKER" > "$jellyfin_key_file"
jellyfin_backup_dir="$tmp_dir/jellyfin-backups"
mkdir -p "$jellyfin_backup_dir"
printf 'zip-bytes' > "$jellyfin_backup_dir/jellyfin-backup-20260101.zip"

JELLYFIN_BACKUP_KEY_FILE="$jellyfin_key_file" \
  JELLYFIN_BACKUP_DIR="$jellyfin_backup_dir" \
  STUB_MODE=jellyfin-backup \
  "$jellyfin_bin" >/dev/null

assert_absent() {
  local needle="$1"
  local file="$2"
  if grep -qF -- "$needle" "$file"; then
    echo "unexpected secret marker found in $file" >&2
    exit 1
  fi
}

# Verify neither inert marker appears in curl argv
assert_absent "Authorization: Bot $DISCORD_MARKER" "$CMDLINE_LOG"
assert_absent "Token=$JELLYFIN_MARKER" "$CMDLINE_LOG"
assert_absent "$DISCORD_MARKER" "$CMDLINE_LOG"
assert_absent "$JELLYFIN_MARKER" "$CMDLINE_LOG"

# Verify headers were passed via --config
grep -qF "header = \"Authorization: Bot $DISCORD_MARKER\"" "$CONFIG_LOG"
grep -qF "header = \"Authorization: MediaBrowser Client=Backup, Device=JellyfinBackup, DeviceId=jellyfin-backup, Version=1, Token=$JELLYFIN_MARKER\"" "$CONFIG_LOG"

# 4. Edge case: quotes and backslashes are safely escaped in --config and stay off argv
SPECIAL_DISCORD='INERT_QUOTE"BACKSLASH\DISCORD'
SPECIAL_JELLYFIN='INERT_QUOTE"BACKSLASH\JELLYFIN'
printf "DISCORD_BOT_TOKEN='%s'\n" "$SPECIAL_DISCORD" > "$hermes_env"
printf '%s\r\n' "$SPECIAL_JELLYFIN" > "$jellyfin_key_file"

DISCORD_ENV_FILE="$hermes_env" STUB_MODE=discord-post "$discord_bin" post "special" >/dev/null
JELLYFIN_BACKUP_KEY_FILE="$jellyfin_key_file" \
  JELLYFIN_BACKUP_DIR="$jellyfin_backup_dir" \
  STUB_MODE=jellyfin-backup \
  "$jellyfin_bin" >/dev/null

assert_absent "$SPECIAL_DISCORD" "$CMDLINE_LOG"
assert_absent "$SPECIAL_JELLYFIN" "$CMDLINE_LOG"
grep -qF 'header = "Authorization: Bot INERT_QUOTE\"BACKSLASH\\DISCORD"' "$CONFIG_LOG"
grep -qF 'header = "Authorization: MediaBrowser Client=Backup, Device=JellyfinBackup, DeviceId=jellyfin-backup, Version=1, Token=INERT_QUOTE\"BACKSLASH\\JELLYFIN"' "$CONFIG_LOG"

# 5. Edge case: embedded newlines are rejected
printf 'DISCORD_BOT_TOKEN=%s\n' $'"line1\nline2"' > "$hermes_env"
if DISCORD_ENV_FILE="$hermes_env" STUB_MODE=discord-post "$discord_bin" post "bad" 2>/dev/null; then
  echo "expected discord-notify to reject newline in token" >&2
  exit 1
fi

printf 'line1\nline2\n' > "$jellyfin_key_file"
if JELLYFIN_BACKUP_KEY_FILE="$jellyfin_key_file" \
  JELLYFIN_BACKUP_DIR="$jellyfin_backup_dir" \
  STUB_MODE=jellyfin-backup \
  "$jellyfin_bin" 2>/dev/null; then
  echo "expected jellyfin-create-backup to reject embedded newline in key" >&2
  exit 1
fi

echo "curl-auth-config: all checks passed"
