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
            locations."= /api/0/info" = {
              proxyPass = "http://127.0.0.1:5600/api/0/info";
              extraConfig = ''
                if ($request_method != GET) { return 405; }
                proxy_set_header Host 127.0.0.1;
                proxy_set_header Authorization "";
                access_log off;
              '';
            };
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
            exec python3 -P ${./activity-tracking/work_timer.py} "$@"
          '';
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
        systemd.user.services.activitywatch-wayland = {
          Unit = {
            Description = "ActivityWatch Wayland window and idle watcher";
            After = [ "graphical-session.target" ];
            PartOf = [ "graphical-session.target" ];
            StartLimitIntervalSec = 0;
          };
          Service = {
            ExecStart = lib.getExe pkgs.aw-watcher-window-wayland;
            Restart = "on-failure";
            RestartSec = 5;
            UMask = "0077";
            LockPersonality = true;
            NoNewPrivileges = true;
            RestrictNamespaces = true;
          };
          Install.WantedBy = [ "graphical-session.target" ];
        };

        systemd.user.services.work-timer = {
          Unit = {
            Description = "Local work timer and ActivityWatch presence watcher";
            After = [
              "activitywatch.service"
              "graphical-session.target"
              "pipewire-pulse.service"
            ];
            PartOf = [ "graphical-session.target" ];
            StartLimitIntervalSec = 0;
          };
          Service = {
            ExecStart = "${lib.getExe workTimer} daemon";
            Restart = "on-failure";
            RestartSec = 5;
            StateDirectory = "work-timer";
            StateDirectoryMode = "0700";
            UMask = "0077";
            LockPersonality = true;
            NoNewPrivileges = true;
            RestrictNamespaces = true;
          };
          Install.WantedBy = [ "graphical-session.target" ];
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
