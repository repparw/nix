{ lib, ... }:
{
  # The pinned Go toolchain is too old to build the Reddit HTML scraper
  # from glanceapp/glance@1cfc5e0, shipped in 0.8.9.
  den.aspects.nixos-services.provides.edge.nixos.containers.glance.config =
    { pkgs, ... }:
    {
      services.glance.package = lib.mkIf (lib.versionOlder pkgs.glance.version "0.8.9") (
        pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
          pname = "glance";
          version = "0.8.9";
          src = pkgs.fetchurl {
            url = "https://github.com/glanceapp/glance/releases/download/v${finalAttrs.version}/glance-linux-arm64.tar.gz";
            hash = "sha256-U1lEu11BOOuzhBTkdwI6JIfolFDyHCPoPNoTx7WvjN8=";
          };
          sourceRoot = ".";
          installPhase = "install -Dm755 glance $out/bin/glance";
          nativeInstallCheckInputs = [ pkgs.versionCheckHook ];
          doInstallCheck = true;
          meta = pkgs.glance.meta // {
            platforms = [ "aarch64-linux" ];
          };
        })
      );
    };
}
