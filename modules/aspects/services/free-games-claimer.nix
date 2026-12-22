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
        notifyStateDir = "${cfg.configDir}/free-games-claimer-notify";
        claimer = inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.free-games-claimer;
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
        discordNotify = servicesLib.mkDiscordNotify cfg.discordChannelId;
        claimDiff = pkgs.writeText "claim-diff.jq" (builtins.readFile ./free-games-claimer/claim-diff.jq);

        claimScript = pkgs.writeShellApplication {
          name = "free-games-claim";
          runtimeInputs = with pkgs; [
            coreutils
            nodejs_24
            xorg-server
            x11vnc
          ];
          text = ''
            export FGC_STATE_DIR="''${FGC_STATE_DIR:-${stateDir}}"
            export FGC_CLAIMER_DIR=${claimer}/lib/node_modules/free-games-claimer
            ${builtins.readFile ./free-games-claimer/claim.sh}
          '';
        };

        notifyScript = pkgs.writeShellApplication {
          name = "free-games-notify";
          runtimeInputs = with pkgs; [
            coreutils
            discordNotify
            gnugrep
            jq
            python3
            util-linux
          ];
          text = ''
            export FGC_NOTIFY_STATE_DIR="''${FGC_NOTIFY_STATE_DIR:-${notifyStateDir}}"
            export FGC_CLAIM_DIFF=${claimDiff}
            ${builtins.readFile ./free-games-claimer/notify.sh}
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

        systemd.tmpfiles.rules = [
          "d ${stateDir} 0700 fgc fgc - -"
          "d ${stateDir}/data 0700 fgc fgc - -"
          "d ${stateDir}/logs 0700 fgc fgc - -"
          "d ${notifyStateDir} 0700 root root - -"
        ];

        fonts.packages = with pkgs; [
          noto-fonts
          noto-fonts-color-emoji
        ];

        systemd.services.free-games-claimer = {
          description = "Claim free games on Epic and GOG";
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          unitConfig = {
            StartLimitIntervalSec = "23h";
            StartLimitBurst = 4;
          };
          environment = {
            HOME = stateDir;
            FGC_STATE_DIR = stateDir;
            FGC_DATA_DIR = "${stateDir}/data";
            EG_MOBILE = "0";
            FGC_CHROME_PATH = "${pkgs.chromium}/bin/chromium";
            FGC_ENABLE_VNC = "0";
            SHOW = "0";
            WIDTH = "1920";
            HEIGHT = "1080";
            TIMEOUT = "90";
            LOGIN_TIMEOUT = "600";
          };
          preStart = ''
            mkdir -p "$FGC_DATA_DIR/browser" "$FGC_DATA_DIR/screenshots/epic-games/failed" "$FGC_DATA_DIR/screenshots/gog"
          '';
          serviceConfig = {
            Type = "oneshot";
            Restart = "no";
            RestartForceExitStatus = "75";
            RestartSec = "45min";
            User = "fgc";
            Group = "fgc";
            ExecStart = "${claimScript}/bin/free-games-claim";
            ExecStopPost = "+${notifyScript}/bin/free-games-notify";
            TimeoutStartSec = "2h";
            MemoryMax = "3G";
            TasksMax = 1024;
            UMask = "0077";
            NoNewPrivileges = true;
            PrivateTmp = true;
            ProtectSystem = "strict";
            ProtectHome = "read-only";
            ReadWritePaths = [
              stateDir
              notifyStateDir
            ];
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
        pkgs.runCommand "check-free-games-claimer"
          {
            nativeBuildInputs = with pkgs; [
              bash
              coreutils
              gnugrep
              jq
              python3
              util-linux
            ];
          }
          ''
            export PYTHONDONTWRITEBYTECODE=1
            python3 ${./free-games-claimer}/claim-diff.test.py
            python3 ${./free-games-claimer}/notify.test.py
            python3 ${./free-games-claimer}/claim.test.py
            touch $out
          '';
    };
}
