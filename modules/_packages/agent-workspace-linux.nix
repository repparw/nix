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
  kdePackages,
  libgcc,
  libxcb,
  libxkbcommon,
  openbox,
  python3,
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
    install -Dm755 "$src" "$out/libexec/agent-workspace-linux"
    makeWrapper ${lib.getExe python3} "$out/bin/agent-workspace-linux" \
      --add-flags "-I ${../scripts/agent-workspace.py} $out/libexec/agent-workspace-linux" \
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
    timeout 30 ${lib.getExe python3} -I ${../_tests/agent-workspace.py} "$out/bin/agent-workspace-linux"
    runHook postInstallCheck
  '';

  meta = {
    description = "Private Linux desktops for agents over MCP or the CLI";
    homepage = "https://github.com/agent-sh/agent-workspace-linux";
    license = lib.licenses.mit;
    mainProgram = "agent-workspace-linux";
    platforms = [ "x86_64-linux" ];
  };
})
