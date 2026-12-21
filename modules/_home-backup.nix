{
  lib,
  pkgs,
  home,
  paths,
  requiredDirectories,
  extraPaths ? [ ],
}:
''
  #!${pkgs.bash}/bin/bash
  set -euo pipefail
  home=${lib.escapeShellArg home}
  if [[ ! -d "$home" || "$(realpath -e -- "$home")" != "$home" ]]; then
    echo "Expected a backup home directory: $home" >&2
    exit 1
  fi
  found=0
  for path in ${
    lib.escapeShellArgs (extraPaths ++ map (relative: "${home}/${relative}") requiredDirectories)
  }; do
    if [[ ! -d "$path" || "$(realpath -e -- "$path")" != "$path" ]]; then
      echo "Expected a backup directory: $path" >&2
      exit 1
    fi
    printf '%s\n' "$path"
    found=1
  done
  for relative in ${lib.escapeShellArgs paths}; do
    path="$home/$relative"
    if [[ -e "$path" || -L "$path" ]] &&
       [[ "$(realpath -e -- "''${path%/*}")" == "''${path%/*}" ]]; then
      printf '%s\n' "$path"
      found=1
    fi
  done
  if [[ "$found" -eq 0 ]]; then
    echo "No backup paths found under $home" >&2
    exit 1
  fi
''
