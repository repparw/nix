{ den, ... }:
{
  # Temporary T3 Code update until the fleet pin includes the nixpkgs bump
  # PR #589125 (0.1.8 -> 0.1.16). The overlay imports the PR head's own
  # package definitions with the pinned pkgs, so version, hashes, and
  # patches stay upstream's. Rev/hash below track the PR head; when the
  # head moves, update rev, hash, the version guard, and the validate
  # floor together. The t3code-bump watcher retires this file once the
  # pin contains the PR merge commit.
  den.aspects.ai.provides.t3code.provides.to-hosts.nixos =
    { lib, ... }:
    {
      nixpkgs.overlays = lib.mkBefore [
        (
          final: prev:
          let
            prHead = prev.fetchFromGitHub {
              owner = "NixOS";
              repo = "nixpkgs";
              rev = "4c57be71daa852a5834c06c25f056ea680aa8556";
              hash = "sha256-UtV3eZa68OjTlDBPnscP4OF9dl9UUHWoz6ehQlk/1YI=";
            };

            t3codePr = prev.callPackage "${prHead}/pkgs/by-name/t3/t3code/package.nix" { };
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
