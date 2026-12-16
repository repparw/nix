{
  den,
  inputs,
  lib,
  ...
}:
let
  # Temporary import of nixos/modules/tasks/auto-upgrade.nix from NixOS/nixpkgs#599560
  # adding `system.autoUpgrade.rollback.{enable,timeout,healthCheck}` for live-switch
  # automatic rollback until the PR reaches our nixpkgs pin.
  autoUpgradeModule = builtins.fetchurl {
    url = "https://raw.githubusercontent.com/NixOS/nixpkgs/2f331058f3dc4cb7028f13ea1cf053ffbacae3dc/nixos/modules/tasks/auto-upgrade.nix";
    sha256 = "sha256-BWD96JQd7u0e77EErkLvKdtwvJd0PWGTrpJf4AErIKE=";
  };
  # Probe only the pinned module's option declarations. Checking the live
  # module graph would see our own backport and recurse, and a full
  # nixosSystem evaluation would force a whole extra system configuration.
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
