{
  lib,
  pkgs,
  home,
  paths,
  requiredDirectories,
  sqlite,
  liveHome,
  extraPaths ? [ ],
}:
let
  frozen = lib.concatMap (db: [
    db
    "${db}-wal"
    "${db}-journal"
  ]) sqlite;
in
''
  #!${pkgs.bash}/bin/bash
  set -euo pipefail
  home=${lib.escapeShellArg home}
  if [[ ! -d "$home" || "$(realpath -e -- "$home")" != "$home" ]]; then
    echo "Expected a backup home directory: $home" >&2
    exit 1
  fi
  found=0
  required=(${
    lib.escapeShellArgs (extraPaths ++ map (relative: "${home}/${relative}") requiredDirectories)
  })
  for path in "''${required[@]}"; do
    if [[ ! -d "$path" || "$(realpath -e -- "$path")" != "$path" ]]; then
      echo "Expected a backup directory: $path" >&2
      exit 1
    fi
    printf '%s\n' "$path"
    found=1
  done
  for relative in ${lib.escapeShellArgs (paths ++ lib.optionals (!liveHome) frozen)}; do
    path="$home/$relative"
    if [[ -e "$path" || -L "$path" ]] &&
       [[ "$(realpath -e -- "''${path%/*}")" == "''${path%/*}" ]]; then
      printf '%s\n' "$path"
      found=1
    fi
  done
  ${lib.optionalString (liveHome && sqlite != [ ]) ''
    databases=(${lib.escapeShellArgs sqlite})
    for relative in "''${databases[@]}"; do
      source="$home/$relative"
      if [[ ! -e "$source" && ! -L "$source" ]]; then
        continue
      fi
      if [[ ! -f "$source" || ! -s "$source" || "$(realpath -e -- "$source")" != "$source" ]]; then
        echo "Expected a regular SQLite database: $source" >&2
        exit 1
      fi
      target="''${RUNTIME_DIRECTORY:?}/home/$relative"
      stage="''${target%/*}"
      install -d -m 0700 "$stage"
      asOwner=()
      if (( EUID == 0 )); then
        chown --reference="$home" "$stage"
        asOwner=(setpriv --reuid="$(stat -c %u "$home")" --regid="$(stat -c %g "$home")" --clear-groups --reset-env)
      fi
      sqlite=("''${asOwner[@]}" "$(command -v sqlite3)" -list -readonly -nofollow -noinit -batch -bail)
      umask 077
      "''${sqlite[@]}" "$source" '.timeout 30000' ".backup '$target'"
      test "$("''${sqlite[@]}" "$target" 'PRAGMA quick_check')" = ok
      printf '%s\n' "$target"
      found=1
    done
  ''}
  if [[ "$found" -eq 0 ]]; then
    echo "No backup paths found under $home" >&2
    exit 1
  fi
''
