{ inputs, lib, ... }:
let
  # Backport NixOS/nixpkgs#606571 only until our pin provides the OIDC options.
  path = "services/web-apps/wealthfolio.nix";
  pinned = import "${inputs.nixpkgs}/nixos/modules/${path}" {
    inherit lib;
    config = { };
    pkgs = { };
  };
  needsBackport = !(pinned.options.services.wealthfolio ? oidc);
  module = builtins.fetchurl {
    url = "https://raw.githubusercontent.com/NixOS/nixpkgs/67be4fe1397ec12895e19527a882d3d0c80c436d/nixos/modules/${path}";
    sha256 = "sha256-5Ph/1bJhRY5UuVRlw3JdyWAte+xLPUEbr4beJrof7x8=";
  };
in
{
  den.aspects.nixos-services.provides.wealthfolio.nixos.containers.wealthfolio.config = {
    disabledModules = lib.optional needsBackport path;
    imports = lib.optional needsBackport module;
  };
}
