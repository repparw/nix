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
      let
        systemctl = pkgs.writeShellScript "systemctl" ''
          [[ "$1" == is-active && "''${!#}" != "$failed" ]]
        '';
        checkHost =
          name: host:
          let
            c = host.config;
            inherit (c.system.autoUpgrade) rollback;
            units =
              lib.optional c.services.openssh.enable "sshd.service"
              ++ lib.optional c.services.tailscale.enable "tailscaled.service";
            check = pkgs.writeShellScript "health-${name}" (
              lib.replaceStrings [ "${c.systemd.package}/bin/systemctl" ] [ "${systemctl}" ] (
                builtins.unsafeDiscardStringContext rollback.healthCheck
              )
            );
          in
          assert lib.assertMsg (
            rollback.enable && rollback.timeout == "60s"
          ) "${name} lost its upgrade rollback policy";
          ''
            failed= ${check}
            for unit in ${lib.escapeShellArgs units}; do
              if failed="$unit" ${check}; then
                echo "${name} accepted an inactive $unit" >&2
                exit 1
              fi
            done
          '';
      in
      pkgs.runCommand "check-auto-upgrade-rollback" { } ''
        ${lib.concatStrings (lib.mapAttrsToList checkHost inputs.self.nixosConfigurations)}
        touch "$out"
      '';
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
