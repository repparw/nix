{
  den,
  lib,
  ...
}:
{
  den.aspects.nixos-services.provides.automations = {
    service-registry = {
      name = "automations";
      definition = {
        auth = "bypass";
        backupRelativePath = "automations";
      };
    };

    nixos =
      { config, pkgs, ... }:
      let
        cfg = config.modules.services;
        this = config.modules.automations;
        serviceName = "automations";
        stateDir = "${cfg.configDir}/${serviceName}";
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
        discordNotify = servicesLib.mkDiscordNotify pkgs cfg.discordChannelId;
        python3 = lib.getExe pkgs.python3;

        extract8bitdo = pkgs.writeText "extract-8bitdo.py" (
          builtins.readFile ./automations/extract-8bitdo.py
        );
        extractNixosRelease = pkgs.writeText "extract-nixos-release.py" (
          builtins.readFile ./automations/extract-nixos-release.py
        );
        notifyScript = pkgs.writeText "notify.py" (builtins.readFile ./automations/notify.py);
        notify = pkgs.writeShellApplication {
          name = "automations-notify";
          runtimeInputs = [ pkgs.python3 ];
          text = ''
            export DISCORD_NOTIFY="''${DISCORD_NOTIFY:-${lib.getExe discordNotify}}"
            exec python3 ${notifyScript} "$@"
          '';
        };

        jobsFile = pkgs.writeText "automations-jobs.yaml" ''
          name: 8BitDo Ultimate 2C firmware
          url: https://support.8bitdo.com/
          user_visible_url: https://support.8bitdo.com/#ultimate-2c-wireless
          filter:
            - shellpipe: ${python3} ${extract8bitdo}
          ---
          name: NixOS latest release notes
          url: https://nixos.org/manual/nixos/unstable/release-notes
          filter:
            - shellpipe: ${python3} ${extractNixosRelease}
        '';

        reportConfigFile = pkgs.writeText "automations-urlwatch.yaml" ''
          display:
            new: false
          job_defaults:
            max_tries: 3
          report:
            text:
              details: true
              footer: false
            shell:
              enabled: true
              command: [${lib.getExe notify}]
              ignore_stdout: true
        '';

        urlwatchAutomations = pkgs.writeShellApplication {
          name = "urlwatch-automations";
          runtimeInputs = [
            pkgs.urlwatch
            pkgs.coreutils
          ];
          text = ''
            state_dir="''${AUTOMATIONS_STATE_DIR:-${stateDir}}"
            effective_jobs="$state_dir/jobs-effective.yaml"
            if [ -s "$state_dir/extra-jobs.yaml" ]; then
              { cat ${jobsFile}; printf '\n---\n'; cat "$state_dir/extra-jobs.yaml"; } > "$effective_jobs"
            else
              cp ${jobsFile} "$effective_jobs"
            fi
            exec urlwatch \
              --urls "$effective_jobs" \
              --config ${reportConfigFile} \
              --cache "$state_dir/cache.db"
          '';
        };
      in
      {
        options.modules.automations.envFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            Optional env file for the notify reporter, with
            SIDETONE_WEBHOOK_URL and/or AUTOMATIONS_WEBHOOK_URLS
            (whitespace or comma separated webhook URLs receiving
            Sidetone-shaped JSON posts). Provisioned from sops on the
            host; when unset, only Discord delivery is configured.
          '';
        };

        config = {
          systemd.tmpfiles.rules = [
            "d ${stateDir} 0750 root root - -"
          ];

          systemd.services.urlwatch = {
            description = "Check watched pages with urlwatch and notify on changes";
            serviceConfig = {
              Type = "oneshot";
              ExecStart = lib.getExe urlwatchAutomations;
            }
            // lib.optionalAttrs (this.envFile != null) {
              EnvironmentFile = this.envFile;
            };
          };

          systemd.timers.urlwatch = {
            description = "Run urlwatch page checks every six hours";
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnCalendar = "*-*-* 00/6:13:00";
              Persistent = true;
              RandomizedDelaySec = "5min";
            };
          };
        };
      };
  };
}
