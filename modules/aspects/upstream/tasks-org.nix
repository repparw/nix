{ ... }:
let
  # Use the recipe from NixOS/nixpkgs#518221 until the pin provides tasks-org.
  tasksOrgPackage = builtins.fetchurl {
    url = "https://raw.githubusercontent.com/NixOS/nixpkgs/68e19592a6d35b03cb050e499d051cff6f8c9539/pkgs/by-name/ta/tasks-org/package.nix";
    sha256 = "sha256-ROHXY5AJiH9B1iarpvCKinvIpAr4HuXXdIcjIwnHq1I=";
  };
in
{
  den.aspects.gui.provides.guiApps.nixos.nixpkgs.overlays = [
    (
      final: prev:
      prev.lib.optionalAttrs (!(prev ? tasks-org)) {
        tasks-org = final.callPackage tasksOrgPackage { };
      }
    )
  ];
}
