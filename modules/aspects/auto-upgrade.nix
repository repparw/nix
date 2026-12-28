{
  inputs,
  lib,
  ...
}:
{
  den.aspects.auto-upgrade.nixos = { config, ... }: {
    system.configurationRevision = inputs.self.rev or (inputs.self.dirtyRev or null);

    system.autoUpgrade = {
      enable = true;
      flake = "github:repparw/nix/deploy";
      upgrade = false;
      operation = "switch";
      dates = "03:30";
      randomizedDelaySec = "10min";
      persistent = true;
      allowReboot = lib.mkDefault false;

      rollback = {
        enable = true;
        timeout = "60s";
        healthCheck = ''
          set -euo pipefail
          ${lib.optionalString config.services.openssh.enable "${config.systemd.package}/bin/systemctl is-active --quiet sshd.service"}
          ${lib.optionalString config.services.tailscale.enable "${config.systemd.package}/bin/systemctl is-active --quiet tailscaled.service"}
        '';
      };
    };
  };

  # Exercise the selected module on lock bumps as well as cleanup PRs.
  perSystem = { pkgs, ... }: {
    checks.auto-upgrade-rollback =
      assert lib.all (
        name:
        lib.assertMsg inputs.self.nixosConfigurations.${name}.config.system.autoUpgrade.rollback.enable
          "${name} has automatic upgrade rollback disabled"
      ) (lib.attrNames inputs.self.nixosConfigurations);
      pkgs.runCommandLocal "check-auto-upgrade-rollback" { } "touch $out";
  };

  # Headless servers reboot into new kernels/initrds during their maintenance window.
  den.aspects.server.nixos.system.autoUpgrade = {
    allowReboot = true;
    rebootWindow = {
      lower = "03:00";
      upper = "05:00";
    };
  };
}
