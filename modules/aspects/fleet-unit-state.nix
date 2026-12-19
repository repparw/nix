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
      prune = pkgs.writeShellApplication {
        name = "fleet-unit-prune";
        runtimeInputs = with pkgs; [
          coreutils
          findutils
        ];
        text = builtins.readFile ./fleet-unit-state/prune.sh;
      };
      trackedUnits = [ "restic-backups-offsite.service" ];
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
      options.modules.fleet-unit-state.prune = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        description = "Activation cleanup that removes retained state for untracked units";
      };
      config = lib.mkMerge [
        {
          modules.fleet-unit-state.snapshot = snapshot;
          modules.fleet-unit-state.record = record;
          modules.fleet-unit-state.prune = prune;
          environment.systemPackages = [ snapshot ];
          systemd.tmpfiles.rules = [ "d ${stateDir} 0700 root root -" ];
          system.activationScripts.fleet-unit-state-prune.text = ''
            ${lib.getExe prune} ${lib.escapeShellArgs trackedUnits}
          '';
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
