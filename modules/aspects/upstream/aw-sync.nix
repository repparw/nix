{ ... }:
let
  # Temporary aw-sync package until the pinned nixpkgs includes
  # NixOS/nixpkgs#602812 (aw-sync: init at 0.14.2). The aw-sync watcher
  # retires this file once the pin contains the PR merge commit.
  overlay =
    final: prev:
    prev.lib.optionalAttrs (!(prev ? aw-sync)) {
      aw-sync = final.rustPlatform.buildRustPackage {
        pname = "aw-sync";
        inherit (prev.aw-server-rust)
          version
          src
          cargoDeps
          buildInputs
          preCheck
          ;
        __structuredAttrs = true;

        patches = [
          # Fix panics when parsing comma-separated CLI arguments.
          (final.fetchpatch {
            url = "https://github.com/ActivityWatch/aw-server-rust/commit/b0422a7788fb53395808dec53ed80b0661564ea4.patch";
            hash = "sha256-OX2PzHiGAodewrvzGs70LG4TsNVmqBJJTiA5B2Xo4EQ=";
          })
        ];

        postPatch = ''
          # Avoid ambiguous workspace features in cargo-auditable.
          substituteInPlace aw-sync/Cargo.toml \
            --replace-fail '"clap", "ctrlc"' '"dep:clap", "dep:ctrlc"'
          substituteInPlace aw-sync/src/main.rs \
            --replace-fail 'version = "0.1"' 'version = "${prev.aw-server-rust.version}"'
        '';

        nativeBuildInputs = [
          final.pkg-config
          final.perl
        ];

        buildAndTestSubdir = "aw-sync";
        cargoBuildFlags = [ "--bin=aw-sync" ];

        nativeInstallCheckInputs = [ final.versionCheckHook ];
        doInstallCheck = true;

        meta = {
          description = "Synchronize ActivityWatch data between devices";
          homepage = "https://github.com/ActivityWatch/aw-server-rust/tree/master/aw-sync";
          changelog = "https://github.com/ActivityWatch/activitywatch/releases/tag/v${prev.aw-server-rust.version}";
          mainProgram = "aw-sync";
          platforms = final.lib.platforms.linux;
          license = final.lib.licenses.mpl20;
        };
      };
    };
in
{
  den.aspects.desktop.nixos.nixpkgs.overlays = [ overlay ];
}
