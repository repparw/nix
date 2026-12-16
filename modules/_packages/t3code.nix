{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  makeWrapper,
  dpkg,
  desktop-file-utils,
  wrapGAppsHook3,
  xdg-utils,
  cloudflared,
  codex,
  gh,
  git,
  vulkan-loader,
  alsa-lib,
  at-spi2-core,
  cairo,
  cups,
  dbus,
  expat,
  glib,
  gtk3,
  libgbm,
  libGL,
  libsecret,
  libpulseaudio,
  pipewire,
  libx11,
  libxcb,
  libxcomposite,
  libxdamage,
  libxext,
  libxfixes,
  libxkbcommon,
  libxrandr,
  nspr,
  nss,
  pango,
  systemdLibs,
  fromYaml,
  sums,
  linux,
}:
let
  manifest = fromYaml (builtins.readFile linux);
  version = lib.throwIf (
    builtins.match "[0-9]+[.][0-9]+[.][0-9]+" manifest.version == null
  ) "Invalid T3 Code release version" manifest.version;
  base = "https://github.com/pingdotgg/t3code/releases/download/v${version}";
  unique =
    name:
    lib.findSingle (item: item.url == name) (throw "Missing T3 Code release asset ${name}") (
      throw "Duplicate T3 Code release asset ${name}"
    );
  archives = lib.filter (item: item != null) (
    map (
      line:
      let
        match = builtins.match "([0-9a-f]{64})  (.+)" line;
      in
      if match == null then
        null
      else
        {
          sha256 = builtins.head match;
          url = builtins.elemAt match 1;
        }
    ) (lib.splitString "\n" (builtins.readFile sums))
  );
  arch =
    {
      x86_64-linux = "x64";
      aarch64-linux = "arm64";
    }
    .${stdenv.hostPlatform.system};
  cli = unique "t3-${version}-linux-${arch}.tar.gz" archives;
  deb = unique "T3-Code-${version}-amd64.deb" manifest.files;

  wrapperArgs = ''
    --prefix PATH : ${
      lib.makeBinPath [
        codex
        gh
        git
      ]
    } \
    --set-default T3CODE_CLOUDFLARED_PATH ${lib.getExe cloudflared} \
    --set-default T3CODE_TELEMETRY_ENABLED false
  '';

  common = {
    inherit version;
    nativeBuildInputs = [
      autoPatchelfHook
      makeWrapper
    ];
    dontStrip = true;
    strictDeps = true;
    autoPatchelfFlags = [ "--preserve-origin" ];
    # The release includes both glibc and musl variants of native addons.
    preFixup = ''
      find "$out" -type f -path '*musl*/*.node' -delete
    '';
  };
in
rec {
  t3code-cli-bin = stdenv.mkDerivation (
    common
    // {
      pname = "t3code-cli-bin";
      src = fetchurl {
        url = "${base}/${cli.url}";
        inherit (cli) sha256;
      };
      buildInputs = [
        stdenv.cc.cc.lib
        vulkan-loader
      ];
      installPhase = ''
        runHook preInstall
        mkdir -p "$out/libexec/t3code" "$out/bin"
        cp -r . "$out/libexec/t3code"
        makeWrapper "$out/libexec/t3code/t3" "$out/bin/t3" \
          --set-default T3CODE_RESOURCE_MONITOR_PATH "$out/libexec/t3code/resource-monitor/linux-${arch}/t3-resource-monitor" \
          ${wrapperArgs}
        runHook postInstall
      '';
      doInstallCheck = true;
      installCheckPhase = ''
        export HOME="$TMPDIR"
        test -x "$out/libexec/t3code/resource-monitor/linux-${arch}/t3-resource-monitor"
        test -s "$out/libexec/t3code/client/index.html"
        "$out/bin/t3" --version | grep -Fx "t3 v${version}"
        "$out/bin/t3" serve --help >/dev/null
      '';
      meta = {
        mainProgram = "t3";
        platforms = [
          "x86_64-linux"
          "aarch64-linux"
        ];
      };
    }
  );

  t3code-desktop-bin = stdenv.mkDerivation (
    common
    // {
      pname = "t3code-desktop-bin";
      src = fetchurl {
        url = "${base}/${deb.url}";
        hash = "sha512-${deb.sha512}";
      };
      nativeBuildInputs = common.nativeBuildInputs ++ [
        dpkg
        wrapGAppsHook3
      ];
      dontWrapGApps = true;
      buildInputs = [
        stdenv.cc.cc.lib
        alsa-lib
        at-spi2-core
        cairo
        cups
        dbus.lib
        expat
        glib
        gtk3
        libgbm
        libsecret
        libx11
        libxcb
        libxcomposite
        libxdamage
        libxext
        libxfixes
        libxkbcommon
        libxrandr
        nspr
        nss
        pango
        systemdLibs
      ];
      # Electron loads graphics, sound and screen sharing libraries with dlopen.
      runtimeDependencies = [
        libGL
        libpulseaudio
        pipewire
        libsecret
      ];
      dontUnpack = true;
      installPhase = ''
        runHook preInstall
        dpkg-deb -x "$src" .
        mkdir -p "$out"/{bin,libexec,share}
        mv opt/T3*/ "$out/libexec/t3code"
        mv usr/share/icons "$out/share/"
        # Home Manager starts the server from the selected desktop package.
        ln -s ${lib.getExe t3code-cli-bin} "$out/bin/t3"
        runHook postInstall
      '';
      preFixup = common.preFixup + ''
        makeWrapper "$out/libexec/t3code/t3code" "$out/bin/t3code-desktop" \
          "''${gappsWrapperArgs[@]}" \
          --prefix PATH : ${
            lib.makeBinPath [
              desktop-file-utils
              xdg-utils
            ]
          } \
          --set T3CODE_DISABLE_AUTO_UPDATE true \
          --set-default T3CODE_DESKTOP_LAUNCHER_PATH "$out/bin/t3code-desktop" \
          ${wrapperArgs}
      '';
      doInstallCheck = true;
      installCheckPhase = ''
        export HOME="$TMPDIR"
        test -s "$out/libexec/t3code/resources/app.asar"
        cd "$out/libexec/t3code/resources/app.asar.unpacked"
        ELECTRON_RUN_AS_NODE=1 "$out/bin/t3code-desktop" -e '
          const term = require("node-pty").spawn("bash", ["-c", "echo ready"]);
          term.onData(data => process.stdout.write(data));
          term.onExit(({ exitCode }) => process.exit(exitCode));
        ' | grep ready
      '';
      meta = {
        mainProgram = "t3code-desktop";
        platforms = [ "x86_64-linux" ];
      };
    }
  );
}
