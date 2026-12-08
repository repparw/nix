{ den, ... }:
let
  # Temporary local copy of nixos/modules/tasks/auto-upgrade.nix adding
  # `system.autoUpgrade.rollback.{enable,timeout,healthCheck}` for live-switch
  # automatic rollback until the upstream NixOS/nixpkgs PR reaches our pin.
  # Once merged and pinned, delete this file and move the `system.autoUpgrade.rollback`
  # settings block below into `modules/aspects/auto-upgrade.nix`.
  patchedAutoUpgrade =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.system.autoUpgrade;
    in
    {
      options.system.autoUpgrade = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Whether to periodically upgrade NixOS to the latest version.
          '';
        };

        operation = lib.mkOption {
          type = lib.types.enum [
            "switch"
            "boot"
          ];
          default = "switch";
          example = "boot";
          description = ''
            Whether to run `nixos-rebuild switch` or `nixos-rebuild boot`.
          '';
        };

        flake = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "github:kloenk/nix";
          description = ''
            The Flake URI of the NixOS configuration to build.
            Disables `system.autoUpgrade.channel`.
          '';
        };

        channel = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            The URI of the NixOS channel to use for automatic upgrades.
          '';
        };

        upgrade = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Disable adding `--upgrade` when `channel` is not set.
          '';
        };

        flags = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = ''
            Additional flags passed to `nixos-rebuild`.
          '';
        };

        dates = lib.mkOption {
          type = lib.types.str;
          default = "04:40";
          description = ''
            How often or when upgrade occurs (`systemd.time(7)`).
          '';
        };

        allowReboot = lib.mkOption {
          default = false;
          type = lib.types.bool;
          description = ''
            Reboot into the new generation if kernel, modules, or initrd changed.
          '';
        };

        randomizedDelaySec = lib.mkOption {
          default = "0";
          type = lib.types.str;
          description = ''
            Randomized delay before each automatic upgrade (`systemd.time(7)`).
          '';
        };

        fixedRandomDelay = lib.mkOption {
          default = false;
          type = lib.types.bool;
          description = ''
            Make the randomized delay consistent between runs.
          '';
        };

        rebootWindow = lib.mkOption {
          default = null;
          type =
            with lib.types;
            nullOr (submodule {
              options = {
                lower = lib.mkOption {
                  type = lib.types.strMatching "[[:digit:]]{2}:[[:digit:]]{2}";
                  description = "Lower limit of the reboot window";
                };
                upper = lib.mkOption {
                  type = lib.types.strMatching "[[:digit:]]{2}:[[:digit:]]{2}";
                  description = "Upper limit of the reboot window";
                };
              };
            });
          description = ''
            Time window (HH:MM) during which reboots are allowed when `allowReboot` is enabled.
          '';
        };

        persistent = lib.mkOption {
          default = true;
          type = lib.types.bool;
          description = ''
            Persist timer state across power-downs.
          '';
        };

        runGarbageCollection = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Whether to run `nix-gc.service` after a successful upgrade.
          '';
        };

        rollback = {
          enable = lib.mkEnableOption "automatic rollback of failed live upgrades";

          timeout = lib.mkOption {
            type = lib.types.str;
            default = "60s";
            example = "120s";
            description = ''
              Systemd time span before the rollback guard reverts an unconfirmed
              live switch back to the previous generation.
            '';
          };

          healthCheck = lib.mkOption {
            type = lib.types.nullOr lib.types.lines;
            default = null;
            description = ''
              Optional shell script run after activating the new generation with
              `test`. Must exit 0 before `timeout` to commit the generation;
              otherwise the previous generation is restored.
            '';
          };
        };
      };

      config = lib.mkIf cfg.enable {
        assertions = [
          {
            assertion = !((cfg.channel != null) && (cfg.flake != null));
            message = "The options 'system.autoUpgrade.channel' and 'system.autoUpgrade.flake' cannot both be set.";
          }
          {
            assertion = (cfg.runGarbageCollection -> config.nix.enable);
            message = "The option 'system.autoUpgrade.runGarbageCollection = true' requires 'nix.enable = true'.";
          }
          {
            assertion = (cfg.rollback.enable -> cfg.operation == "switch");
            message = "The option 'system.autoUpgrade.rollback.enable = true' requires 'system.autoUpgrade.operation = \"switch\"'.";
          }
        ];

        system.autoUpgrade.flags = (
          if cfg.flake == null then
            [ "--no-build-output" ]
            ++ lib.optionals (cfg.channel != null) [
              "-I"
              "nixpkgs=${cfg.channel}/nixexprs.tar.xz"
            ]
          else
            [
              "--refresh"
              "--flake ${cfg.flake}"
            ]
        );

        systemd.services.nixos-upgrade = {
          description = "NixOS Upgrade";
          restartIfChanged = false;
          unitConfig.X-StopOnRemoval = false;
          unitConfig.OnSuccess = lib.optional (
            cfg.runGarbageCollection && config.nix.enable
          ) "nix-gc.service";
          serviceConfig.Type = "oneshot";

          environment =
            config.nix.envVars
            // {
              inherit (config.environment.sessionVariables) NIX_PATH;
              HOME = "/root";
            }
            // config.networking.proxy.envVars;

          path = with pkgs; [
            coreutils
            gnutar
            xz.bin
            gzip
            gitMinimal
            config.nix.package.out
            config.programs.ssh.package
          ];

          script =
            let
              nixos-rebuild = "${config.system.build.nixos-rebuild}/bin/nixos-rebuild";
              date = "${pkgs.coreutils}/bin/date";
              readlink = "${pkgs.coreutils}/bin/readlink";
              shutdown = "${config.systemd.package}/bin/shutdown";
              systemctl = "${config.systemd.package}/bin/systemctl";
              systemd-run = "${config.systemd.package}/bin/systemd-run";
              nix-env = "${config.nix.package.out}/bin/nix-env";
              upgradeFlag = lib.optional (cfg.channel == null && cfg.upgrade) "--upgrade";
              healthCheckScript =
                if cfg.rollback.healthCheck != null then
                  pkgs.writeShellScript "nixos-upgrade-health-check" cfg.rollback.healthCheck
                else
                  null;
              liveSwitchWithRollback = ''
                prev="$(${readlink} -f /run/current-system)"
                tmpdir="$(mktemp -d /run/nixos-upgrade-build.XXXXXX)"
                trap 'rm -rf "$tmpdir"' EXIT

                (cd "$tmpdir" && ${nixos-rebuild} build ${toString (cfg.flags ++ upgradeFlag)})
                built="$(${readlink} -f "$tmpdir/result")"

                if [ "$built" = "$prev" ]; then
                  echo "System is already at $built; nothing to activate."
                  exit 0
                fi

                ${lib.optionalString cfg.allowReboot ''
                  booted="$(${readlink} /run/booted-system/{initrd,kernel,kernel-modules})"
                  built_boot="$(${readlink} "$built"/{initrd,kernel,kernel-modules})"
                  if [ "$booted" != "$built_boot" ]; then
                    ${nix-env} -p /nix/var/nix/profiles/system --set "$built"
                    "$built/bin/switch-to-configuration" boot
                    ${lib.optionalString (cfg.rebootWindow != null) ''
                      current_time="$(${date} +%H:%M)"
                      lower="${cfg.rebootWindow.lower}"
                      upper="${cfg.rebootWindow.upper}"
                      if [[ "$lower" < "$upper" ]]; then
                        if [[ "$current_time" > "$lower" ]] && [[ "$current_time" < "$upper" ]]; then
                          do_reboot="true"
                        else
                          do_reboot="false"
                        fi
                      else
                        if [[ "$current_time" < "$upper" ]] || [[ "$current_time" > "$lower" ]]; then
                          do_reboot="true"
                        else
                          do_reboot="false"
                        fi
                      fi
                      if [ "$do_reboot" != true ]; then
                        echo "Outside of configured reboot window, skipping reboot."
                        exit 0
                      fi
                    ''}
                    ${shutdown} -r +1
                    exit 0
                  fi
                ''}

                guard="nixos-upgrade-rollback-guard"
                ${systemctl} stop "$guard.timer" "$guard.service" 2>/dev/null || true
                ${systemctl} reset-failed "$guard.timer" "$guard.service" 2>/dev/null || true

                # Arm an independent rollback timer that survives switch-to-configuration daemon-reload.
                ${systemd-run} \
                  --unit="$guard" \
                  --on-active=${lib.escapeShellArg cfg.rollback.timeout} \
                  --property=X-StopOnReconfiguration=false \
                  --property=X-StopOnRemoval=false \
                  -- "$prev/bin/switch-to-configuration" test

                revert() {
                  echo "Live upgrade check failed; reverting to $prev" >&2
                  "$prev/bin/switch-to-configuration" test || true
                  ${systemctl} stop "$guard.timer" 2>/dev/null || true
                  exit 1
                }

                if ! "$built/bin/switch-to-configuration" test; then
                  revert
                fi

                ${lib.optionalString (healthCheckScript != null) ''
                  if ! ${healthCheckScript}; then
                    revert
                  fi
                ''}

                ${systemctl} stop "$guard.timer" 2>/dev/null || true
                ${nix-env} -p /nix/var/nix/profiles/system --set "$built"
                "$built/bin/switch-to-configuration" boot
              '';
            in
            if cfg.rollback.enable then
              liveSwitchWithRollback
            else if cfg.allowReboot then
              ''
                ${nixos-rebuild} boot ${toString (cfg.flags ++ upgradeFlag)}
                booted="$(${readlink} /run/booted-system/{initrd,kernel,kernel-modules})"
                built="$(${readlink} /nix/var/nix/profiles/system/{initrd,kernel,kernel-modules})"
                if [ "$booted" = "$built" ]; then
                  ${nixos-rebuild} ${cfg.operation} ${toString cfg.flags}
                else
                  ${shutdown} -r +1
                fi
              ''
            else
              ''
                ${nixos-rebuild} ${cfg.operation} ${toString (cfg.flags ++ upgradeFlag)}
              '';

          startAt = cfg.dates;
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
        };

        systemd.timers.nixos-upgrade = {
          timerConfig = {
            RandomizedDelaySec = cfg.randomizedDelaySec;
            FixedRandomDelay = cfg.fixedRandomDelay;
            Persistent = cfg.persistent;
          };
        };
      };
    };
in
{
  den.aspects.auto-upgrade.nixos =
    { config, lib, ... }:
    {
      disabledModules = [ "tasks/auto-upgrade.nix" ];
      imports = [ patchedAutoUpgrade ];

      # Move this block into `modules/aspects/auto-upgrade.nix` once the
      # upstream NixOS/nixpkgs PR reaches our pin and this file is deleted.
      system.autoUpgrade.rollback = {
        enable = true;
        timeout = "60s";
        healthCheck = ''
          set -euo pipefail
          ${lib.optionalString config.services.openssh.enable "systemctl is-active --quiet sshd.service"}
          ${lib.optionalString config.services.tailscale.enable "systemctl is-active --quiet tailscaled.service"}
        '';
      };
    };
}
