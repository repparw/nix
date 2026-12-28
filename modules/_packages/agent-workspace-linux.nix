{
  lib,
  stdenvNoCC,
  autoPatchelfHook,
  fetchurl,
  makeWrapper,
  at-spi2-core,
  bash,
  coreutils,
  dbus,
  imagemagick,
  jq,
  kdePackages,
  libgcc,
  libxcb,
  libxkbcommon,
  openbox,
  util-linux,
  wayland,
  wl-clipboard,
  xauth,
  xclip,
  xdotool,
  xdpyinfo,
  xorg-server,
  xprop,
  xwayland,
  xwininfo,
}:
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "agent-workspace-linux";
  version = "0.8.3";

  src = fetchurl {
    url = "https://github.com/agent-sh/agent-workspace-linux/releases/download/v${finalAttrs.version}/agent-workspace-linux-x86_64-unknown-linux-gnu";
    hash = "sha256-XKN8xtGUKtsdYGcY3WL5o8MHbYOg9AoxEdca1CGDk+c=";
  };

  dontUnpack = true;
  nativeBuildInputs = [
    autoPatchelfHook
    makeWrapper
  ];
  buildInputs = [
    libgcc
    libxcb
    libxkbcommon
  ];

  # The Wayland client is loaded dynamically by the workspace daemon.
  runtimeDependencies = [ wayland ];

  installPhase = ''
    runHook preInstall
    install -Dm755 "$src" "$out/bin/agent-workspace-linux"
    wrapProgram "$out/bin/agent-workspace-linux" \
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
      ' \
      --set-default AGENT_WORKSPACE_ATSPI_REGISTRY ${at-spi2-core}/share/dbus-1/accessibility-services/org.a11y.atspi.Registry.service \
      --suffix PATH : ${
        lib.makeBinPath [
          bash
          coreutils
          dbus
          imagemagick
          kdePackages.kwin
          kdePackages.kservice
          kdePackages.libkscreen
          openbox
          util-linux
          wl-clipboard
          xauth
          xclip
          xdotool
          xdpyinfo
          xorg-server
          xprop
          xwayland
          xwininfo
        ]
      }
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
        ${lib.getExe jq} -e --arg expected "$expected" '
          .start_preview | .session.backend == $expected and .missing_hidden_workspace_ack
        '
    }
    checkSession kwin
    checkSession x11 --session x11
    runHook postInstallCheck
  '';

  meta = {
    description = "CLI for private Linux desktops for agents";
    homepage = "https://github.com/agent-sh/agent-workspace-linux";
    license = lib.licenses.mit;
    mainProgram = "agent-workspace-linux";
    platforms = [ "x86_64-linux" ];
  };
})
