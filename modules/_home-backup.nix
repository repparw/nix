{
  lib,
  pkgs,
  home,
  paths,
  requiredDirectories,
  sqlite ? [ ],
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
  # Keep output under the root-only service directory. The source is opened read-only.
  for relative in ${lib.escapeShellArgs sqlite}; do
    source="$home/$relative"
    if [[ ! -e "$source" && ! -L "$source" ]]; then continue; fi
    [[ -f "$source" && -s "$source" && "$(realpath -e -- "$source")" == "$source" ]] || exit 1
    [[ "$(head -c 15 -- "$source")" == "SQLite format 3" ]] || exit 1
    target="''${RUNTIME_DIRECTORY:?}/home/$relative"
    install -d -m 0700 "''${target%/*}"
    (cd "''${target%/*}" && ${lib.getExe pkgs.sqlite} -readonly -nofollow -noinit -batch -bail "$source" '.timeout 30000' '.backup snapshot.tmp')
    mv "''${target%/*}/snapshot.tmp" "$target"
    [[ "$(${lib.getExe pkgs.sqlite} -readonly -noinit "$target" 'PRAGMA quick_check')" == ok ]] || exit 1
    printf '%s\n' "$target"
    found=1
  done
  if [[ "$found" -eq 0 ]]; then
    echo "No backup paths found under $home" >&2
    exit 1
  fi
''
