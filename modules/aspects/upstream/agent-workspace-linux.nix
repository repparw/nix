{ ... }:
let
  # Use the source build from NixOS/nixpkgs#608644 until it reaches the fleet pin.
  recipe = builtins.fetchurl {
    url = "https://raw.githubusercontent.com/NixOS/nixpkgs/50b5d33811a80a64b5af3312b83edfe653f9d2b4/pkgs/by-name/ag/agent-workspace-linux/package.nix";
    sha256 = "sha256-3Gh+cm+gBMGE3wCaN77XncGeX4E9bCc/Ff81XOpUnMo=";
  };
in
{
  den.aspects.ai.provides.agent-workspace.nixos.nixpkgs.overlays = [
    (
      final: prev:
      prev.lib.optionalAttrs (!(prev ? agent-workspace-linux)) {
        agent-workspace-linux = final.callPackage recipe { };
      }
    )
  ];
}
