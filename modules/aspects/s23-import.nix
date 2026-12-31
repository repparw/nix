{
  den.aspects.alpha.provides.to-users.homeManager =
    { pkgs, ... }:
    let
      importer = pkgs.writeShellApplication {
        name = "s23-import";
        runtimeInputs = with pkgs; [
          coreutils
          diffutils
          jq
          rclone
        ];
        text = builtins.readFile ../scripts/backup/s23-import.sh;
      };
    in
    {
      systemd.user.services.s23-import = {
        Unit = {
          Description = "Import approved S23 exports into Alpha's backed-up Documents";
          Requires = [ "rclone-config.service" ];
          After = [ "rclone-config.service" ];
        };
        Service = {
          Type = "oneshot";
          ExecStart = "${importer}/bin/s23-import";
          TimeoutStartSec = "5min";
          Nice = 15;
          IOSchedulingClass = "idle";
        };
      };
      systemd.user.timers.s23-import = {
        Unit.Description = "Check for S23 exports before Alpha's nightly backups";
        Timer = {
          OnCalendar = "*-*-* 00:30:00";
          Persistent = true;
        };
        Install.WantedBy = [ "timers.target" ];
      };
    };
}
