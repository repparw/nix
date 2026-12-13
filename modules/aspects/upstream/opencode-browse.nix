{ den, ... }:
{
  # Keep the recipe from NixOS/nixpkgs#585097 local until the pinned
  # nixpkgs provides Browse. The watcher can then delete this file.
  den.aspects.ai.provides.browse-desktop.provides.to-hosts.nixos.nixpkgs.overlays = [
    (final: _prev: {
      opencode-browse = final.callPackage (
        {
          lib,
          stdenv,
          fetchurl,
          autoPatchelfHook,
          makeWrapper,
          jq,
          coreutils,
        }:

        let
          # The Rust CLI is published as one native npm package per platform.
          # The @opencode/browse npm package is now only a Node.js launcher.
          targets = {
            x86_64-linux = {
              name = "linux-x64";
              hash = "sha512-bVPL/X5FAm3i4Qf4Mm83cSaxn6eZjgbA102nK9P2FLaHmVwI/LRFtM4mXP8kMwXNwuWOrSBXQ7unp/6WlIswZw==";
            };
            aarch64-linux = {
              name = "linux-arm64";
              hash = "sha512-gm9NlROIQdzYbxydiPG0tiu17et/noENYzDTRABMw7gWFx15JynGy0POVDItH77Oj56+vsTx0ihfT5lD1MLCdg==";
            };
            x86_64-darwin = {
              name = "darwin-x64";
              hash = "sha512-8D663FjD4I3NRUk0x66Tl6VnGa3S16a3bZJ+VrE1DCFbeLXUOvJ+Nbs0WwwO4qCwI9lOsLS0ujHTCwVejTwsNQ==";
            };
            aarch64-darwin = {
              name = "darwin-arm64";
              hash = "sha512-7lL6MyJfQNm/0N4lFDm2uOSm5wQTknVurOQ+CpNiiL4kQaW5ELUv1ycTxE8gzdPKXcJ2Ove5eqcj18mr8uksNA==";
            };
          };
          target = targets.${stdenv.hostPlatform.system};
        in
        stdenv.mkDerivation (finalAttrs: {
          pname = "opencode-browse";
          version = "0.3.1";
          strictDeps = true;
          __structuredAttrs = true;

          src = fetchurl {
            url = "https://registry.npmjs.org/@opencode/browse-${target.name}/-/browse-${target.name}-${finalAttrs.version}.tgz";
            inherit (target) hash;
          };

          sourceRoot = "package";
          dontBuild = true;

          nativeBuildInputs = [
            makeWrapper
            jq
            coreutils
          ]
          ++ lib.optionals stdenv.hostPlatform.isLinux [ autoPatchelfHook ];

          buildInputs = lib.optionals stdenv.hostPlatform.isLinux [ stdenv.cc.cc.lib ];

          installPhase = ''
            runHook preInstall
            install -Dm755 bin/browse "$out/bin/browse"
            runHook postInstall
          '';

          # Nix owns updates; do not let the upstream updater replace this binary.
          postFixup = ''
            wrapProgram "$out/bin/browse" --set OPENCODE_BROWSER_AUTO_UPDATE off
          '';

          doInstallCheck = true;
          installCheckPhase = ''
            runHook preInstallCheck
            export HOME="$TMPDIR/home"
            mkdir -p "$HOME"
            test "$("$out/bin/browse" --version)" = "${finalAttrs.version}"
            status=0
            printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"nixpkgs","version":"1"}}}' \
              | timeout 15 "$out/bin/browse" mcp > "$TMPDIR/initialize.json" || status=$?
            test "$status" -eq 0 || test "$status" -eq 130
            jq -se 'any(.[]; .id == 1 and .result.serverInfo.name == "browse" and .result.serverInfo.version == "${finalAttrs.version}")' \
              "$TMPDIR/initialize.json"
            runHook postInstallCheck
          '';

          meta = {
            description = "MCP server and CLI for automating a signed-in Chromium browser";
            homepage = "https://github.com/anomalyco/browse";
            changelog = "https://github.com/anomalyco/browse/releases/tag/v${finalAttrs.version}";
            license = lib.licenses.mit;
            maintainers = with lib.maintainers; [ repparw ];
            mainProgram = "browse";
            sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
            platforms = builtins.attrNames targets;
          };
        })
      ) { };
    })
  ];
}
