{
  lib,
  stdenvNoCC,
  makeWrapper,
  jq,
  agent-workspace-linux,
}:
stdenvNoCC.mkDerivation {
  inherit (agent-workspace-linux) pname version meta;
  dontUnpack = true;
  nativeBuildInputs = [ makeWrapper ];
  nativeInstallCheckInputs = [ jq ];

  installPhase = ''
    runHook preInstall
    makeWrapper ${lib.getExe agent-workspace-linux} "$out/bin/agent-workspace-linux" \
      --run '
        # Preserve global permission options and any explicit session or profile.
        needsKwin() {
          while true; do
            case "$1" in
              --permissions) shift 2 || return 1 ;;
              --permissions=*) shift ;;
              *) break ;;
            esac
          done
          [[ "$1" == workspace && "$2" == start ]] || return 1
          for arg in "$@"; do
            case "$arg" in --profile|--session) return 1 ;; esac
          done
        }
        if needsKwin "$@"; then
          set -- "$@" --session kwin
        fi
      '
    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    export HOME="$TMPDIR/home" XDG_RUNTIME_DIR="$TMPDIR/runtime"
    mkdir -m 700 "$HOME" "$XDG_RUNTIME_DIR"
    checkSession() {
      expected="$1"
      shift
      "$out/bin/agent-workspace-linux" workspace start --dry-run "$@" |
        jq -e --arg expected "$expected" '
          .start_preview | .session.backend == $expected and .missing_hidden_workspace_ack
        '
    }
    checkSession kwin
    checkSession x11 --session x11
    runHook postInstallCheck
  '';
}
