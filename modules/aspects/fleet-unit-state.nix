{ den, ... }:
{
  den.aspects.fleet-unit-state.nixos =
    {
      config,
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
          findutils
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
      trackedJobs = [
        "restic-backups-offsite"
      ]
      ++ config.modules.fleet-unit-state.retainedJobs
      ++ map (name: "rsync-job-${name}") (lib.attrNames config.services.rsync.jobs);
      trackedUnits = lib.unique (map (job: "${job}.service") trackedJobs);
    in
    {
      options.modules.fleet-unit-state.retainedJobs = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Additional one-shot services whose failed result is retained until a successful rerun";
      };
      options.modules.fleet-unit-state.snapshot = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        description = "Local failed units and retained scheduled job failures";
      };
      options.modules.fleet-unit-state.record = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        description = "Completion hook that retains a unit's last failed result";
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
          systemd.services = lib.genAttrs trackedJobs (_: {
            serviceConfig = {
              ExecStopPost = [ "+${lib.getExe record} %n" ];
              ReadWritePaths = [ stateDir ];
            };
          });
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
