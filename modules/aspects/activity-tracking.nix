{ ... }:
{
  # Keep the unauthenticated desktop API on loopback. Tailscale terminates
  # HTTPS and mounts only the write-only import endpoint over the tailnet.
  den.aspects.activity-tracking.provides.phone-import.nixos =
    { config, lib, ... }:
    {
      systemd.services.aw-phone-https = {
        description = "Serve Android ActivityWatch imports over the tailnet";
        wantedBy = [ "multi-user.target" ];
        wants = [ "tailscaled.service" ];
        after = [ "tailscaled.service" ];
        serviceConfig = {
          ExecStart = "${lib.getExe config.services.tailscale.package} serve --https=8444 --set-path=/api/0/import http://127.0.0.1:5600/api/0/import";
          Restart = "always";
          RestartSec = "15s";
        };
      };
    };

  den.aspects.activity-tracking.homeManager =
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
}
