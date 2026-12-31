{ pkgs }:
let
  # Render the same retention hook as the service, using a disposable local repository.
  machine =
    verifiedDrive:
    pkgs.nixos {
      imports = [
        (import ../aspects/backup.nix { den = null; }).den.aspects.backup.nixos
        (import ../aspects/persistence.nix { inputs = { }; }).den.aspects.persistence.provides.schema.nixos
      ];
      modules.backup = {
        inherit verifiedDrive;
        exports.services = {
          unit = "app-export.service";
          statusFile = "/export/manifest.json";
        };
      };
      modules.backup.retentionArgs = [ "--keep-last 1" ];
      services.restic.backups.offsite = {
        repository = "repo";
        passwordFile = "/unused";
      };
      system.stateVersion = "26.05";
    };
  hook =
    verified:
    let
      config = (machine verified).config;
      report = builtins.head config.services.restic.backups.offsite.paths;
    in
    pkgs.writeText "post-backup" (
      builtins.replaceStrings [ report "/export/" ] [ "$PWD/report.json" "$PWD/export/" ]
        config.systemd.services.restic-backups-offsite.postStart
    );
in
pkgs.runCommandLocal "backup-exports"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.restic
    ];
    postBackup = hook false;
    verifiedPostBackup = hook true;
  }
  ''
    python3 -B ${./backup-exports.py} ${../scripts/prepare-backup-exports.py}
    touch "$out"
  ''
