{ den, ... }:
{
  # Temporary server-only build overlay; headless package selection is permanent in roles.nix.
  den.aspects.server.nixos =
    { lib, ... }:
    {
      nixpkgs.overlays = lib.mkAfter [
        (final: prev: {
          t3code-server =
            if prev ? t3code-cli then
              prev.t3code-cli
            else
              let
                nodePlatform = final.stdenv.hostPlatform.node.platform;
                nodeArch = final.stdenv.hostPlatform.node.arch;
                nodejs = final.nodejs_26;
              in
              (prev.t3code.override {
                t3code-unwrapped = prev.t3code.unwrapped.overrideAttrs {
                  # Reuse the pinned source and dependency fetcher, but never
                  # build the desktop bundle or ship dev/desktop node_modules.
                  buildPhase = ''
                    runHook preBuild
                    pnpm exec vp run --filter t3 build
                    runHook postBuild
                  '';
                  desktopItems = [ ];
                  installPhase = ''
                    runHook preInstall

                    # Reinstall server runtime dependencies only so dev, desktop,
                    # and mobile packages are not copied into the headless output.
                    rm -rf node_modules apps/server/node_modules
                    pnpm install --offline --prod --ignore-scripts --frozen-lockfile --filter t3

                    if [[ -d apps/server/node_modules/onnxruntime-node/bin/napi-v6 ]]; then
                      find apps/server/node_modules/onnxruntime-node/bin/napi-v6 -mindepth 2 -maxdepth 2 \
                        ! -path '*/${nodePlatform}/${nodeArch}' -exec rm -r {} +
                    fi

                    mkdir -p "$out/bin" "$out/libexec/t3code/apps/server"
                    cp --recursive --no-preserve=mode node_modules "$out/libexec/t3code"
                    cp --recursive --no-preserve=mode apps/server/{node_modules,dist} \
                      "$out/libexec/t3code/apps/server"
                    find "$out/libexec/t3code" \( -xtype l -o -name '*.map' \) -delete
                    makeWrapper ${prev.lib.getExe nodejs} "$out/bin/t3" \
                      --add-flags "$out/libexec/t3code/apps/server/dist/bin.mjs"

                    runHook postInstall
                  '';
                  # Run the native addon smoke check with standalone Node instead of
                  # Electron so headless builds never pull Electron at build time.
                  installCheckPhase = ''
                    runHook preInstallCheck

                    cd "$out/libexec/t3code/apps/server"
                    ${prev.lib.getExe nodejs} --input-type=module -e '
                      import "onnxruntime-node";
                      import { getAvailableBackends } from "transcribe-cpp";
                      if (!getAvailableBackends().some(backend => backend.kind === "cpu")) {
                        throw new Error("Native speech CPU backend is unavailable");
                      }
                    '

                    runHook postInstallCheck
                  '';
                };
              }).overrideAttrs
                (old: {
                  pname = "t3code-server";
                  meta = old.meta // {
                    mainProgram = "t3";
                  };
                });
        })
      ];
    };
}
