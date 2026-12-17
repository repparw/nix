{ den, ... }:
let
  # Temporary import of nixos/modules/tasks/auto-upgrade.nix from NixOS/nixpkgs#599560
  # adding `system.autoUpgrade.rollback.{enable,timeout,healthCheck}` for live-switch
  # automatic rollback until the PR reaches our nixpkgs pin.
  # Once merged and pinned, delete this file and move the `system.autoUpgrade.rollback`
  # settings block below into `modules/aspects/auto-upgrade.nix`.
  autoUpgradeModule = builtins.fetchurl {
    url = "https://raw.githubusercontent.com/NixOS/nixpkgs/2f331058f3dc4cb7028f13ea1cf053ffbacae3dc/nixos/modules/tasks/auto-upgrade.nix";
    sha256 = "sha256-BWD96JQd7u0e77EErkLvKdtwvJd0PWGTrpJf4AErIKE=";
  };
in
{
  den.aspects.auto-upgrade.nixos =
    { config, lib, ... }:
    {
      disabledModules = [ "tasks/auto-upgrade.nix" ];
      imports = [ autoUpgradeModule ];

      # Move this block into `modules/aspects/auto-upgrade.nix` once
      # NixOS/nixpkgs#599560 reaches our pin and this file is deleted.
      system.autoUpgrade.rollback = {
        enable = true;
        timeout = "60s";
        healthCheck = ''
          set -euo pipefail
          ${lib.optionalString config.services.openssh.enable "${config.systemd.package}/bin/systemctl is-active --quiet sshd.service"}
          ${lib.optionalString config.services.tailscale.enable "${config.systemd.package}/bin/systemctl is-active --quiet tailscaled.service"}
        '';
      };
    };
}
