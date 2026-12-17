{
  lib,
  pkgs,
  home,
  required,
  optional,
}:
''
  #!${pkgs.bash}/bin/bash
  set -euo pipefail
  home=${lib.escapeShellArg home}
  for directory in ${lib.escapeShellArgs required}; do
    if [[ ! -d "$directory" || "$(realpath -e -- "$directory")" != "$directory" ]]; then
      echo "Expected a backup directory: $directory" >&2
      exit 1
    fi
    printf '%s\n' "$directory"
  done
  for relative in ${lib.escapeShellArgs optional}; do
    path="$home/$relative"
    if [[ -e "$path" || -L "$path" ]] &&
       [[ "$(realpath -e -- "''${path%/*}")" == "''${path%/*}" ]]; then
      printf '%s\n' "$path"
    fi
  done
''
