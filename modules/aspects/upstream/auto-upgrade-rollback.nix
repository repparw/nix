{
  inputs,
  lib,
  ...
}:
let
  autoUpgradeModule = builtins.fetchurl {
    url = "https://raw.githubusercontent.com/NixOS/nixpkgs/2f331058f3dc4cb7028f13ea1cf053ffbacae3dc/nixos/modules/tasks/auto-upgrade.nix";
    sha256 = "sha256-BWD96JQd7u0e77EErkLvKdtwvJd0PWGTrpJf4AErIKE=";
  };
  autoUpgradePath = "${inputs.nixpkgs}/nixos/modules/tasks/auto-upgrade.nix";
  upstreamOptions =
    if builtins.pathExists autoUpgradePath then
      (import autoUpgradePath {
        config = { };
        pkgs = { };
        inherit lib;
      }).options
    else
      { };
  needsBackport = !((upstreamOptions.system.autoUpgrade or { }) ? rollback);
in
{
  den.aspects.auto-upgrade.nixos = {
    disabledModules = lib.optional needsBackport "tasks/auto-upgrade.nix";
    imports = lib.optional needsBackport autoUpgradeModule;
  };
}
