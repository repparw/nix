{ inputs, ... }:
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

  perSystem = { pkgs, lib, ... }: {
    checks.activitywatch-browser-scope =
      let
        alpha = inputs.self.nixosConfigurations.alpha;
        firefox = alpha.config.home-manager.users.repparw.programs.firefox;
        enrolled = lib.filterAttrs (
          _: profile: builtins.elem alpha.pkgs.firefox-addons.aw-watcher-web profile.extensions.packages
        ) firefox.profiles;
        chromium = lib.filterAttrs (
          name: _: lib.hasPrefix "chromium/policies/managed/" name
        ) alpha.config.environment.etc;
        policies = builtins.toJSON firefox.policies;
      in
      assert lib.attrNames enrolled == [ "default" ];
      assert !(lib.hasInfix "{ef87d84c-2127-493f-b952-5b4e744245bc}" policies);
      assert !(lib.hasInfix "aw-watcher-web" policies);
      assert lib.all (file: !(lib.hasInfix "nglaklhklhcoonedhgnpgddginnjdadi" file.text)) (
        lib.attrValues chromium
      );
      pkgs.runCommand "check-activitywatch-browser-scope" { } "touch $out";
  };
}
