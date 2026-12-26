{ ... }:
{
  den.aspects.activity-tracking = {
    nixos =
      { config, lib, ... }:
      let
        socket = "unix:/run/nginx/aw-phone.sock";
      in
      {
        services.nginx = {
          enable = true;
          virtualHosts.aw-phone = {
            listen = [ { addr = socket; } ];
            locations."/".return = 404;
            locations."= /api/0/import" = {
              proxyPass = "http://127.0.0.1:5600/api/0/import";
              extraConfig = ''
                limit_except POST { deny all; }
                proxy_set_header Host 127.0.0.1;
                access_log off;
              '';
            };
          };
        };

        systemd.services.aw-phone-https = {
          description = "Serve Android ActivityWatch imports over the tailnet";
          wantedBy = [ "multi-user.target" ];
          wants = [
            "tailscaled.service"
            "nginx.service"
          ];
          after = [
            "tailscaled.service"
            "nginx.service"
          ];
          serviceConfig = {
            ExecStart = "${lib.getExe config.services.tailscale.package} serve --https=8444 ${socket}";
            Restart = "always";
            RestartSec = "15s";
          };
        };
      };

    homeManager =
      { lib, pkgs, ... }:
      let
        breakSeconds = 2700;
        breakTargetSeconds = 420;
        shiftSeconds = 14400;
        workTimer = pkgs.writeShellApplication {
          name = "work-timer";
          runtimeInputs = [
            pkgs.python3
            pkgs.libnotify
            pkgs.pulseaudio
            pkgs.systemd
            pkgs.niri
          ];
          text = ''
            export WORK_TIMER_BREAK_SECONDS="''${WORK_TIMER_BREAK_SECONDS:-${toString breakSeconds}}"
            export WORK_TIMER_BREAK_TARGET="''${WORK_TIMER_BREAK_TARGET:-${toString breakTargetSeconds}}"
            export WORK_TIMER_SHIFT_SECONDS="''${WORK_TIMER_SHIFT_SECONDS:-${toString shiftSeconds}}"
            exec python3 ${./activity-tracking/work_timer.py} "$@"
          '';
        };
        mkWatcherService =
          {
            description,
            execStart,
            after ? [ "graphical-session.target" ],
            extraService ? { },
          }:
          {
            Unit = {
              Description = description;
              After = after;
              PartOf = [ "graphical-session.target" ];
              StartLimitIntervalSec = 0;
            };
            Service = extraService // {
              ExecStart = execStart;
              Restart = "on-failure";
              RestartSec = 5;
              UMask = "0077";
              LockPersonality = true;
              NoNewPrivileges = true;
              RestrictNamespaces = true;
            };
            Install.WantedBy = [ "graphical-session.target" ];
          };
      in
      {
        home.packages = [ workTimer ];

        services.activitywatch = {
          enable = true;
          package = pkgs.aw-server-rust;
          extraOptions = [
            "--host"
            "127.0.0.1"
          ];
        };

        # Keep window titles and idle events on the local loopback server.
        systemd.user.services.activitywatch-wayland = mkWatcherService {
          description = "ActivityWatch Wayland window and idle watcher";
          execStart = lib.getExe pkgs.aw-watcher-window-wayland;
        };

        systemd.user.services.work-timer = mkWatcherService {
          description = "Local work timer and ActivityWatch presence watcher";
          after = [
            "activitywatch.service"
            "graphical-session.target"
            "pipewire-pulse.service"
          ];
          execStart = "${lib.getExe workTimer} daemon";
          extraService = {
            StateDirectory = "work-timer";
            StateDirectoryMode = "0700";
          };
        };

        systemd.user.services.activitywatch.Service.UMask = "0077";
      };
  };

  perSystem =
    { pkgs, ... }:
    {
      checks.work-timer-tests =
        pkgs.runCommand "work-timer-tests"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            python ${./activity-tracking/work_timer_test.py} ${./activity-tracking/work_timer.py}
            touch $out
          '';
    };
}
