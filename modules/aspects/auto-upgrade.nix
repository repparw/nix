{
  den,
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
      let
        protected =
          name: host:
          let
            c = host.config;
            inherit (c.system.autoUpgrade) rollback;
            checks =
              lib.optional c.services.openssh.enable "sshd.service"
              ++ lib.optional c.services.tailscale.enable "tailscaled.service";
          in
          lib.assertMsg (
            rollback.enable
            && rollback.timeout == "60s"
            && lib.all (unit: lib.hasInfix "is-active --quiet ${unit}" rollback.healthCheck) checks
          ) "${name} lost its upgrade rollback policy";
      in
      assert lib.all lib.id (lib.mapAttrsToList protected inputs.self.nixosConfigurations);
      pkgs.runCommand "check-auto-upgrade-rollback" { } "touch $out";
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
