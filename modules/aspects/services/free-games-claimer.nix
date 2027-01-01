{
  inputs,
  lib,
  ...
}:
{
  flake-file.inputs.free-games-claimer = {
    url = "github:repparw/free-games-claimer/fleet";
    flake = false;
  };

  den.aspects.nixos-services.provides.free-games-claimer = {
    service-registry = {
      name = "free-games-claimer";
      definition = {
        auth = "bypass";
        backupRelativePath = "free-games-claimer";
      };
    };

    nixos =
      { config, pkgs, ... }:
      let
        cfg = config.modules.services;
        stateDir = "${cfg.configDir}/free-games-claimer";
        notifyStateDir = "${stateDir}-notify";
        claimer = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.free-games-claimer;
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
        discordNotify = servicesLib.mkDiscordNotify cfg.discordChannelId;

        claimScript = pkgs.writeShellApplication {
          name = "free-games-claim";
          runtimeInputs = with pkgs; [
            coreutils
            nodejs_24
            xvfb-run
            x11vnc
          ];
          text = ''
            FGC_CLAIMER_DIR=${claimer}/lib/node_modules/free-games-claimer
            ${builtins.readFile ./free-games-claimer/claim.sh}
          '';
        };
      in
      {
        users.groups.fgc.gid = 348;
        users.users.fgc = {
          isSystemUser = true;
          uid = 348;
          group = "fgc";
          home = stateDir;
        };

        users.groups.fgc-notify = { };
        users.users.fgc-notify = {
          isSystemUser = true;
          group = "fgc-notify";
          extraGroups = [ "fgc" ];
        };

        systemd.tmpfiles.rules = [
          "d ${stateDir} 0710 fgc fgc - -"
          "d ${stateDir}/data 0710 fgc fgc - -"
          "d ${stateDir}/logs 0710 fgc fgc - -"
          "d ${notifyStateDir} 0700 fgc-notify fgc-notify - -"
        ];

        fonts.packages = with pkgs; [
          noto-fonts
          noto-fonts-color-emoji
        ];

        systemd.services.free-games-claimer = {
          description = "Claim free games on GOG";
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          # Distinct instances let systemd propagate MONITOR_* for both outcomes.
          onSuccess = [ "free-games-notify@success.service" ];
          onFailure = [ "free-games-notify@failure.service" ];
          unitConfig = {
            StartLimitIntervalSec = "23h";
            StartLimitBurst = 4;
          };
          environment = {
            HOME = stateDir;
            FGC_STATE_DIR = stateDir;
            FGC_DATA_DIR = "${stateDir}/data";
            FGC_CHROME_PATH = "${pkgs.chromium}/bin/chromium";
            FGC_ENABLE_VNC = "0";
            SHOW = "0";
            WIDTH = "1920";
            HEIGHT = "1080";
            TIMEOUT = "90";
            LOGIN_TIMEOUT = "600";
          };
          preStart = ''
            mkdir -pm 0700 "$FGC_DATA_DIR/browser" "$FGC_DATA_DIR/screenshots/gog"
          '';
          serviceConfig = {
            Type = "oneshot";
            Restart = "no";
            RestartForceExitStatus = "75";
            RestartSec = "45min";
            User = "fgc";
            Group = "fgc";
            ExecStart = "${claimScript}/bin/free-games-claim";
            TimeoutStartSec = "2h";
            MemoryMax = "3G";
            TasksMax = 1024;
            UMask = "0027";
            NoNewPrivileges = true;
            PrivateTmp = true;
            ProtectSystem = "strict";
            ProtectHome = "read-only";
            ReadWritePaths = [ stateDir ];
          };
        };

        systemd.services."free-games-notify@" = {
          description = "Report the GOG claim result";
          # A retry must wait until we have read the previous attempt's files.
          before = [ "free-games-claimer.service" ];
          path = [ discordNotify ];
          environment = {
            DISCORD_ENV_FILE = "%d/hermes-env";
            FGC_STATE_DIR = stateDir;
            FGC_NOTIFY_STATE_DIR = notifyStateDir;
          };
          serviceConfig = {
            Type = "oneshot";
            User = "fgc-notify";
            LoadCredential = "hermes-env:${config.sops.secrets.hermes-env.path}";
            ExecStart = "${lib.getExe pkgs.python3} -I ${./free-games-claimer/notify.py}";
            TimeoutStartSec = "5min";
            MemoryMax = "256M";
            UMask = "0077";
            NoNewPrivileges = true;
            PrivateTmp = true;
            ProtectSystem = "strict";
            ProtectHome = "read-only";
            ReadWritePaths = [ notifyStateDir ];
          };
        };

        systemd.timers.free-games-claimer = {
          description = "Run the free-games claimer daily";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "*-*-* 18:10:00";
            Persistent = true;
            RandomizedDelaySec = "30min";
          };
        };
      };
  };

  perSystem =
    { pkgs, ... }:
    {
      packages.free-games-claimer = pkgs.callPackage "${inputs.free-games-claimer}/package.nix" { };

      checks.free-games-claimer =
        pkgs.runCommandLocal "check-free-games-claimer"
          {
            nativeBuildInputs = with pkgs; [
              bash
              coreutils
              python3
              xvfb-run
            ];
          }
          ''
            export PYTHONDONTWRITEBYTECODE=1
            python3 ${./free-games-claimer}/notify.test.py
            python3 ${./free-games-claimer}/claim.test.py
            touch $out
          '';
    };
}
