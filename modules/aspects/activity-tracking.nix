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
      {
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

        systemd.user.services.activitywatch.Service.UMask = "0077";
      };
  };
}
