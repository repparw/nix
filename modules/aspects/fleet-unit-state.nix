{ den, ... }:
{
  den.aspects.fleet-unit-state.nixos =
    {
      lib,
      pkgs,
      options,
      ...
    }:
    let
      stateDir = "/var/lib/fleet-unit-state";
      snapshot = pkgs.writeShellApplication {
        name = "fleet-unit-snapshot";
        runtimeInputs = with pkgs; [
          coreutils
          gawk
          systemd
        ];
        text = builtins.readFile ./fleet-unit-state/snapshot.sh;
      };
      record = pkgs.writeShellApplication {
        name = "fleet-unit-record";
        runtimeInputs = [ pkgs.coreutils ];
        text = builtins.readFile ./fleet-unit-state/record.sh;
      };
    in
    {
      options.modules.fleet-unit-state.snapshot = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        description = "Local failed systemd units";
      };
      options.modules.fleet-unit-state.record = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        description = "Completion hook that records a unit's last successful run timestamp";
      };
      config = lib.mkMerge [
        {
          modules.fleet-unit-state.snapshot = snapshot;
          modules.fleet-unit-state.record = record;
          environment.systemPackages = [ snapshot ];
          systemd.tmpfiles.rules = [ "d ${stateDir} 0700 root root -" ];
          systemd.services.restic-backups-offsite.serviceConfig = {
            ExecStopPost = [ "+${lib.getExe record} %n" ];
            ReadWritePaths = [ stateDir ];
          };
        }
        (lib.optionalAttrs (options ? environment.persistence) {
          environment.persistence = {
            "/persist".directories = [
              {
                directory = stateDir;
                mode = "0700";
              }
            ];
          };
        })
      ];
    };
}
