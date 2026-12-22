{ ... }:
{
  # Keep the unauthenticated desktop API on loopback. Tailscale terminates
  # HTTPS and can only reach the Android import handler on its private socket.
  den.aspects.activity-tracking.provides.phone-import.nixos =
    { config, pkgs, ... }:
    let
      socket = "/run/aw-phone-import.sock";
    in
    {
      sops.secrets.aw-phone-import = {
        sopsFile = ../../secrets/alpha/activitywatch.sops.yaml;
        key = "token";
      };

      systemd.sockets.aw-phone-import = {
        wantedBy = [ "sockets.target" ];
        socketConfig = {
          ListenStream = socket;
          SocketMode = "0600";
          Accept = true;
          MaxConnections = 4;
        };
      };

      systemd.services."aw-phone-import@" = {
        serviceConfig = {
          StandardInput = "socket";
          LoadCredential = "token:${config.sops.secrets.aw-phone-import.path}";
          ExecStart = "${pkgs.python3}/bin/python3 -I ${../scripts/aw_phone_import.py}";
          DynamicUser = true;
          User = "aw-phone-import";
          PrivateTmp = true;
          ProtectHome = true;
          RuntimeMaxSec = "20s";
          IPAddressDeny = "any";
          IPAddressAllow = "127.0.0.1";
        };
      };

      systemd.services.aw-phone-https = {
        description = "Serve Android ActivityWatch imports over the tailnet";
        wantedBy = [ "multi-user.target" ];
        wants = [ "tailscaled.service" ];
        requires = [ "aw-phone-import.socket" ];
        after = [
          "tailscaled.service"
          "aw-phone-import.socket"
        ];
        serviceConfig = {
          ExecStart = "${config.services.tailscale.package}/bin/tailscale serve --https=8444 unix:${socket}";
          Restart = "always";
          RestartSec = "15s";
        };
      };
    };

  perSystem = { pkgs, ... }: {
    checks.aw-phone-import =
      pkgs.runCommand "check-aw-phone-import"
        {
          nativeBuildInputs = [
            pkgs.python3
            pkgs.aw-server-rust
          ];
        }
        ''
          export HOME=$TMPDIR
          python3 ${../scripts/aw_phone_import.test.py} ${../scripts/aw_phone_import.py}
          touch "$out"
        '';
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
