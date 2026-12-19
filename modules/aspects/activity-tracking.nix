{ den, ... }:
{
  den.aspects.activity-tracking.homeManager =
    { lib, pkgs, ... }:
    {
      home.packages = [ pkgs.aw-sync ];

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

  # Keep ActivityWatch browser data confined to the explicitly enrolled Firefox
  # profile. Do not silently enable the extension in other profiles or browsers.
  perSystem =
    { pkgs, ... }:
    {
      checks.activitywatch-browser-scope =
        pkgs.runCommand "check-activitywatch-browser-scope"
          {
            nativeBuildInputs = with pkgs; [
              gawk
              gnugrep
            ];
          }
          ''
            browser=${./gui/browser.nix}

            if grep -Fq 'nglaklhklhcoonedhgnpgddginnjdadi' "$browser"; then
              echo "ActivityWatch extension enrolled by global Helium policy" >&2
              exit 1
            fi
            if grep -Eiq 'install_url.*aw-watcher-web|aw-watcher-web.*install_url' "$browser"; then
              echo "ActivityWatch extension enrolled by global browser policy" >&2
              exit 1
            fi
            if awk '/default = commonProfile/{exit} {print}' "$browser" | grep -Fq 'aw-watcher-web'; then
              echo "web extension must not be in the shared Firefox profile base" >&2
              exit 1
            fi
            grep -Fq 'aw-watcher-web' "$browser"

            touch $out
          '';
    };
}
