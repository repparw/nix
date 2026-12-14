{ den, ... }:
let
  # Vendored verbatim from NixOS/nixpkgs#589125 (4c57be71daa852a5834c06c25f056ea680aa8556)
  # rather than importing from a fetchFromGitHub derivation (IFD breaks CI's
  # `nix eval --offline` checks, which disable binary caches and cannot build
  # fetchFromGitHub's stdenv closure during evaluation).
  captureHelper =
    {
      lib,
      rustPlatform,
      pkg-config,
      wayland,
      dbus,
      backend,
      src,
      version,
    }:
    rustPlatform.buildRustPackage {
      pname = "t3code-${backend}-snap-shot";
      inherit src version;

      sourceRoot = "${src.name}/native/${backend}-snap-shot";
      cargoHash =
        {
          kde = "sha256-ZbetrRAvnNLLS51IwR9xLb1NhnpFQB4J1ahn4CthJy0=";
          hyprland = "sha256-oki1DAzUJ/8YIFhaJlw2wOukiQMcAaexdJqxDcFXFW4=";
        }
        .${backend};

      nativeBuildInputs = lib.optionals (backend == "hyprland") [ pkg-config ];
      buildInputs = lib.optionals (backend == "hyprland") [ wayland ];
      nativeCheckInputs = lib.optionals (backend == "kde") [ dbus ];

      postPatch = lib.optionalString (backend == "kde") ''
        # The tests start a private bus; /etc/dbus-1 is absent in the sandbox.
        substituteInPlace src/transport_tests.rs \
          --replace-fail '"--session"' '"--config-file=${dbus}/share/dbus-1/session.conf"'
      '';

      postInstall = lib.optionalString (backend == "hyprland") ''
        # The protocol XML files contain the notices required for redistribution.
        mkdir -p "$out/share/t3code/hyprland-capture"
        cp -r protocols "$out/share/t3code/hyprland-capture/"
      '';

      meta = {
        description = "Native ${backend} window capture helper for T3 Code";
        homepage = "https://github.com/pingdotgg/t3code";
        license = lib.licenses.mit;
        platforms = lib.platforms.linux;
        mainProgram = "t3-${backend}-snap-shot";
      };
    };

  unwrapped =
    {
      autoPatchelfHook,
      callPackage,
      cctools,
      copyDesktopItems,
      electron_44,
      fetchFromGitHub,
      installShellFiles,
      jq,
      lib,
      libicns,
      libsecret,
      libxkbcommon,
      makeBinaryWrapper,
      makeDesktopItem,
      nix-update-script,
      nodejs_26,
      pkg-config,
      stdenv,
      swift,
      vulkan-loader,
      writeDarwinBundle,
      xcbuild,
      fetchPnpmDeps,
      pnpm_12,
      pnpmConfigHook,
      pnpmBuildHook,
    }:
    stdenv.mkDerivation (
      finalAttrs:
      let
        appName = "T3 Code (Beta)";
        nodeArch = stdenv.hostPlatform.node.arch;
        electron = electron_44;
        # Upstream package.json requires Node.js 26; the nixpkgs default is still 24.
        nodejs = nodejs_26;
        pnpm = pnpm_12;
        captureHelpers = lib.genAttrs [ "kde" "hyprland" ] (
          backend:
          callPackage captureHelper {
            inherit backend;
            inherit (finalAttrs) src version;
          }
        );
        desktopIcon =
          if stdenv.hostPlatform.isDarwin then
            "assets/prod/black-macos-1024.png"
          else
            "assets/prod/black-universal-1024.png";
      in
      {
        pname = "t3code-unwrapped";
        version = "0.1.16";
        strictDeps = true;
        __structuredAttrs = true;

        src = fetchFromGitHub {
          owner = "pingdotgg";
          repo = "t3code";
          tag = "v${finalAttrs.version}";
          hash = "sha256-g7iwYrCBnxcIZ/oOC7JmHyY3Z32dVq6R5j0+1MJtw8M=";
        };

        nativeBuildInputs = [
          installShellFiles
          jq
          makeBinaryWrapper
          nodejs
          pnpmConfigHook
          pnpmBuildHook
          pnpm
        ]
        ++ lib.optionals stdenv.hostPlatform.isLinux [
          autoPatchelfHook
          copyDesktopItems
          pkg-config
        ]
        ++ lib.optionals stdenv.hostPlatform.isDarwin [
          cctools.libtool
          libicns
          swift
          writeDarwinBundle
          xcbuild
        ];

        buildInputs = lib.optionals stdenv.hostPlatform.isLinux [
          libsecret
          libxkbcommon
          stdenv.cc.cc.lib
          vulkan-loader
        ];

        pnpmWorkspaces = [
          # `...` suffix is used to also include other workspace packages that are
          # directly or indirectly depended on by the listed packages, such as
          # `@t3tools/contracts` and `@t3tools/shared`.
          "@t3tools/monorepo"
          "t3..."
          "@t3tools/desktop..."
          "@t3tools/scripts..."
        ];

        # pnpm <12.20 misses the undici catalog override in frozen installs.
        prePnpmInstall = ''
          substituteInPlace apps/server/package.json \
            --replace-fail '"undici": "catalog:"' '"undici": "8.12.4"'
        '';

        pnpmDeps = fetchPnpmDeps {
          inherit pnpm;
          inherit (finalAttrs)
            pname
            version
            src
            pnpmWorkspaces
            prePnpmInstall
            ;

          fetcherVersion = 5;
          hash = "sha256-BOXiyB77KQ1Yp7/v5T50ptvXt66pxukpJD49RAS7X/k=";
        };

        preBuild = ''
          # pnpm otherwise detects the package version updates below as
          # dependency drift and runs another install, including lifecycle scripts.
          export pnpm_config_verify_deps_before_run=false

          node scripts/update-release-package-versions.ts ${finalAttrs.version}

          # pnpmConfigHook only patches root node_modules. Workspace shims must also
          # use Nix's shell: macOS /bin/sh breaks pnpm's sandbox helper lookup.
          patchShebangs apps/*/node_modules packages/*/node_modules scripts/node_modules
        '';

        pnpmBuildScript = "build:desktop";

        # Some npm packages ship musl and glibc binaries together.
        autoPatchelfIgnoreMissingDeps = [ "libc.musl-*.so.*" ];

        # Speech backends load sibling libraries relative to their own directory.
        autoPatchelfFlags = [ "--preserve-origin" ];

        # Generate the bundle while the packaging scripts still have their dependencies.
        preInstall = lib.optionalString stdenv.hostPlatform.isDarwin ''
          mkdir --parents "$out/Applications/${appName}.app/Contents/"{MacOS,Resources}
          png2icns \
            "$out/Applications/${appName}.app/Contents/Resources/t3code.icns" \
            ${desktopIcon}

          # writeDarwinBundle is a shebangless bash script; run it explicitly via
          # stdenv.shell to avoid Darwin's intermittent ENOEXEC fallback issues.
          ${stdenv.shell} ${lib.getExe writeDarwinBundle} \
            "$out" "${appName}" t3code-desktop t3code

          # Import upstream's usage descriptions without running its packaging CLI.
          pnpm --dir scripts exec node --input-type=module - \
            "$out/Applications/${appName}.app/Contents/Info.plist" <<'EOF'
          import { readFileSync, writeFileSync } from "node:fs";
          import { Effect, Path } from "effect";
          import plist from "plist";
          import { createBuildConfig } from "./build-desktop-artifact.ts";

          const config = createBuildConfig("mac", "dir", "${finalAttrs.version}", false, false);
          const { mac } = await Effect.runPromise(Effect.provide(config, Path.layer));
          const file = process.argv[2];
          const info = plist.parse(readFileSync(file, "utf8"));
          for (const [key, value] of Object.entries(mac.extendInfo)) {
            if (/^NS.*UsageDescription$/.test(key)) info[key] = value;
          }
          writeFileSync(file, plist.build(info));
          EOF
        '';

        installPhase = ''
          runHook preInstall

          # Reinstall runtime dependencies because --prod leaves previously installed
          # build tools in node_modules/.pnpm.
          rm -rf node_modules apps/{server,desktop}/node_modules
          pnpm install --offline --prod --ignore-scripts --frozen-lockfile \
            --filter t3 --filter @t3tools/desktop

          # Match upstream's pruneOnnxBindings for the dictation cleanup worker.
          find apps/server/node_modules/onnxruntime-node/bin/napi-v6 -mindepth 2 -maxdepth 2 \
            ! -path '*/${stdenv.hostPlatform.node.platform}/${nodeArch}' -exec rm -r {} +

          mkdir -p "$out/libexec/t3code"
          cp -r --parents \
            node_modules apps/server/{node_modules,dist} apps/desktop/{node_modules,dist-electron} \
            "$out/libexec/t3code"

          # Electron derives the app name, and with it the safeStorage keyring /
          # Keychain identity, from `productName` or `name`. Use `t3code` like the
          # official builds so encrypted data stays readable across rebrands.
          jq '.name = "t3code" | del(.productName)' apps/desktop/package.json \
            > "$out"/libexec/t3code/apps/desktop/package.json

          install -Dm444 ${desktopIcon} \
            "$out"/libexec/t3code/apps/desktop/prod-resources/icon.png
        ''
        + lib.optionalString stdenv.hostPlatform.isLinux ''
          install -Dm755 \
            native/browser-secret/build/${nodeArch}/t3-browser-secret \
            "$out"/libexec/t3code/apps/desktop/prod-resources/browser-secret/t3-browser-secret

          # Shared Electron uses the unpackaged resource paths in DesktopSnapShot.
          while IFS= read -r file; do
            install -Dm444 "apps/desktop/gnome-extension/$file" \
              "$out/libexec/t3code/apps/desktop/gnome-extension/$file"
          done < <(jq -r '.files[]' apps/desktop/gnome-extension/bundle.json)

          # The setup code rejects symlinks, including for bundled helpers.
          install -Dm755 ${lib.getExe captureHelpers.kde} \
            "$out/libexec/t3code/native/kde-snap-shot/target/release/t3-kde-snap-shot"
          install -Dm755 ${lib.getExe captureHelpers.hyprland} \
            "$out/libexec/t3code/native/hyprland-snap-shot/target/release/t3-hyprland-snap-shot"
          cp -r ${captureHelpers.hyprland}/share/t3code/hyprland-capture/protocols \
            "$out/libexec/t3code/native/hyprland-snap-shot/"
        ''
        + ''

          # Drop dangling workspace links and exclude source maps like upstream.
          find "$out/libexec/t3code" \( -xtype l -o -name '*.map' \) -delete

          makeWrapper ${lib.getExe nodejs} "$out"/bin/t3 \
            --add-flags "$out"/libexec/t3code/apps/server/dist/bin.mjs

          makeWrapper ${lib.getExe electron} "$out"/bin/t3code-desktop \
            --add-flags "$out"/libexec/t3code/apps/desktop \
            --set-default T3CODE_DESKTOP_LAUNCHER_PATH "$out/bin/t3code-desktop" \
            --inherit-argv0
        ''
        + lib.optionalString stdenv.hostPlatform.isDarwin ''
          # Shared Electron looks for the Apple Speech helper in the source tree layout.
          helper=native/apple-speech/build/${nodeArch}/t3-apple-speech
          install -Dm755 "$helper" "$out/libexec/t3code/$helper"

          # Match upstream's single-architecture bundle exclusions, including objc-js.
          find "$out/libexec/t3code" -type d \
            -path '*/prebuilds/darwin-${if stdenv.hostPlatform.isAarch64 then "x64" else "arm64"}' \
            -prune -exec rm -rf {} +
        ''
        + ''
          install -Dm444 ${desktopIcon} \
            "$out"/share/icons/hicolor/1024x1024/apps/t3code.png
          install -Dm444 assets/prod/logo.svg \
            "$out"/share/icons/hicolor/scalable/apps/t3code.svg

          runHook postInstall
        '';

        postInstall = lib.optionalString (stdenv.buildPlatform.canExecute stdenv.hostPlatform) ''
          for shell in bash fish zsh; do
            installShellCompletion --cmd t3 --"$shell" <("$out/bin/t3" --completions "$shell")
          done
        '';

        preFixup = lib.optionalString stdenv.hostPlatform.isLinux ''
          # Load Vulkan with Koffi so Read Aloud's downloaded plugin can find it.
          patchelf --add-needed libvulkan.so.1 \
            "$out/libexec/t3code/node_modules/.pnpm/node_modules/@koromix/koffi-linux-${nodeArch}/linux_${nodeArch}/koffi.node"
        '';

        doInstallCheck = stdenv.hostPlatform.isLinux && stdenv.buildPlatform.canExecute stdenv.hostPlatform;
        installCheckPhase = ''
          runHook preInstallCheck

          # Electron can expose missing C++ dependencies that standalone Node masks.
          cd "$out/libexec/t3code/apps/server"
          ELECTRON_RUN_AS_NODE=1 ${lib.getExe electron} --input-type=module -e '
            import "onnxruntime-node";
            import { getAvailableBackends } from "transcribe-cpp";
            if (!getAvailableBackends().some(backend => backend.kind === "cpu")) {
              throw new Error("Native speech CPU backend is unavailable");
            }
          '

          runHook postInstallCheck
        '';

        desktopItems = [
          (makeDesktopItem {
            name = "t3code";
            desktopName = appName;
            comment = "Minimal web GUI for coding agents";
            exec = "t3code-desktop %U";
            terminal = false;
            icon = "t3code";
            startupWMClass = "com.t3tools.T3Code";
            categories = [ "Development" ];
            mimeTypes = [ "x-scheme-handler/t3code" ];
          })
        ];

        passthru = {
          inherit captureHelpers;
          updateScript = nix-update-script {
            attrPath = "t3code.unwrapped";
            extraArgs = [ "--use-github-releases" ];
          };
        };

        meta = {
          description = "Minimal web GUI for coding agents";
          homepage = "https://t3.codes";
          downloadPage = "https://t3.codes/download";
          changelog = "https://github.com/pingdotgg/t3code/releases/tag/${finalAttrs.src.tag}";
          license = lib.licenses.mit;
          maintainers = with lib.maintainers; [
            _0x4bs3nt
            iamanaws
            qweered
          ];
          mainProgram = "t3code-desktop";
          inherit (nodejs.meta) platforms;
        };
      }
    );

  resourceMonitor =
    {
      darwin,
      lib,
      linkFarm,
      ps,
      rustPlatform,
      stdenv,
      t3code-unwrapped,
    }:
    rustPlatform.buildRustPackage {
      pname = "t3code-resource-monitor";
      inherit (t3code-unwrapped) version src;

      sourceRoot = "${t3code-unwrapped.src.name}/native/resource-monitor";

      cargoHash = "sha256-QartZALjE2BxgfKcV3CJjtG6oSNE/Vcbz2ESx1UrRbk=";

      nativeCheckInputs = lib.optionals stdenv.hostPlatform.isDarwin [
        ps
        (linkFarm "bsd-date" { "bin/date" = lib.getExe' darwin.shell_cmds "date"; })
      ];

      meta = {
        description = "Native resource diagnostics sidecar for T3 Code";
        inherit (t3code-unwrapped.meta)
          homepage
          changelog
          license
          maintainers
          platforms
          ;
        mainProgram = "t3-resource-monitor";
      };
    };

  package =
    {
      lib,
      callPackage,
      cloudflared,
      symlinkJoin,
      makeBinaryWrapper,
      enableAzureDevOps ? false,
      azure-cli,
      azure-cli-extensions,
      enableBitbucket ? false,
      bitbucket-cli,
      enableClaude ? false,
      claude-code,
      enableCodex ? true,
      codex,
      enableCursor ? false,
      code-cursor,
      enableCursorCli ? false,
      cursor-cli,
      enableGitHub ? true,
      gh,
      enableGit ? true,
      git,
      enableGitLab ? false,
      glab,
      enableJujutsu ? false,
      jujutsu,
      enableOpencode ? false,
      opencode,
      enableResourceMonitor ? true,
      enableTelemetry ? false,
      t3code-unwrapped ? callPackage unwrapped { },
      t3code-resource-monitor ? callPackage resourceMonitor { inherit t3code-unwrapped; },
    }:
    let
      runtimePackages =
        lib.optionals enableAzureDevOps [
          (azure-cli.withExtensions [ azure-cli-extensions.azure-devops ])
        ]
        ++ lib.optionals enableBitbucket [ bitbucket-cli ]
        ++ lib.optionals enableClaude [ claude-code ]
        ++ lib.optionals enableCodex [ codex ]
        ++ lib.optionals enableCursor [ code-cursor ]
        ++ lib.optionals enableCursorCli [ cursor-cli ]
        ++ lib.optionals enableGitHub [ gh ]
        ++ lib.optionals enableGit [ git ]
        ++ lib.optionals enableGitLab [ glab ]
        ++ lib.optionals enableJujutsu [ jujutsu ]
        ++ lib.optionals enableOpencode [ opencode ];

      wrapperArgs =
        lib.optionals (runtimePackages != [ ]) [
          "--prefix"
          "PATH"
          ":"
          (lib.makeBinPath runtimePackages)
        ]
        ++ [
          # Use nixpkgs cloudflared for T3 Connect instead of downloading a copy at runtime.
          "--set-default"
          "T3CODE_CLOUDFLARED_PATH"
          (lib.getExe cloudflared)
          # Opt out by default until upstream provides a setting.
          # https://github.com/pingdotgg/t3code/issues/1397
          "--set-default"
          "T3CODE_TELEMETRY_ENABLED"
          (lib.boolToString enableTelemetry)
        ]
        # Both launchers use the separately built resource monitor.
        ++ lib.optionals enableResourceMonitor [
          "--set-default"
          "T3CODE_RESOURCE_MONITOR_PATH"
          (lib.getExe t3code-resource-monitor)
        ];
    in
    symlinkJoin {
      pname = "t3code";
      inherit (t3code-unwrapped) version;
      __structuredAttrs = true;
      strictDeps = true;

      paths = [ t3code-unwrapped ];

      nativeBuildInputs = [ makeBinaryWrapper ];

      postBuild = ''
        wrapProgram "$out/bin/t3" ${lib.escapeShellArgs wrapperArgs}
        if [[ -x "$out/bin/t3code-desktop" ]]; then
          wrapProgram "$out/bin/t3code-desktop" ${lib.escapeShellArgs wrapperArgs} \
            --set-default T3CODE_DESKTOP_LAUNCHER_PATH "$out/bin/t3code-desktop"
        fi
      '';

      passthru = {
        unwrapped = t3code-unwrapped;
        resourceMonitor = t3code-resource-monitor;
      }
      // t3code-unwrapped.passthru;

      meta = {
        # Manually inherit so that pos works
        inherit (t3code-unwrapped.meta)
          description
          homepage
          downloadPage
          changelog
          license
          maintainers
          mainProgram
          platforms
          ;
      };
    };
in
{
  # Temporary T3 Code update until the fleet pin includes the nixpkgs bump
  # PR #589125 (0.1.8 -> 0.1.16). The t3code-bump watcher retires this file
  # once the pin contains the PR merge commit.
  den.aspects.ai.provides.t3code.provides.to-hosts.nixos =
    { lib, ... }:
    {
      nixpkgs.overlays = lib.mkBefore [
        (
          final: prev:
          let
            t3codePr = prev.callPackage package { };
          in
          # Keep the version check in the attribute value: forcing
          # prev.t3code while the overlay result is forced recurses through
          # the by-name package fixed point.
          if prev ? t3code && !(prev ? t3code-cli) then
            {
              t3code = if lib.versionOlder prev.t3code.version "0.1.16" then t3codePr else prev.t3code;
            }
          else
            { }
        )
      ];
    };
}
