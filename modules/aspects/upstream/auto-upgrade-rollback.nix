{ den, ... }:
let
  # Temporary import of nixos/modules/tasks/auto-upgrade.nix from NixOS/nixpkgs#599560
  # adding `system.autoUpgrade.rollback.{enable,timeout,healthCheck}` for live-switch
  # automatic rollback until the PR reaches our nixpkgs pin.
  # Once merged and pinned, delete this file.
  autoUpgradeModule = builtins.fetchurl {
    url = "https://raw.githubusercontent.com/NixOS/nixpkgs/2f331058f3dc4cb7028f13ea1cf053ffbacae3dc/nixos/modules/tasks/auto-upgrade.nix";
    sha256 = "sha256-BWD96JQd7u0e77EErkLvKdtwvJd0PWGTrpJf4AErIKE=";
  };
in
{
  den.aspects.auto-upgrade.nixos = {
    disabledModules = [ "tasks/auto-upgrade.nix" ];
    imports = [ autoUpgradeModule ];
  };
}
