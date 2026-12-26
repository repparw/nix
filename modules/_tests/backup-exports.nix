{ pkgs }:
let
  # Render the same retention hook as the service, using a disposable local repository.
  machine = pkgs.nixos {
    imports = [
      (import ../aspects/backup.nix { den = null; }).den.aspects.backup.nixos
      (import ../aspects/persistence.nix { inputs = { }; }).den.aspects.persistence.provides.schema.nixos
    ];
    modules.backup.exports.app.unit = "app-export.service";
    modules.backup.retentionArgs = [ "--keep-last 1" ];
    services.restic.backups.offsite = {
      repository = "repo";
      passwordFile = "/unused";
    };
    system.stateVersion = "26.05";
  };
  hook = machine.config.systemd.services.restic-backups-offsite.postStart;
  report = builtins.head machine.config.services.restic.backups.offsite.paths;
in
pkgs.runCommandLocal "backup-exports"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.restic
    ];
    postBackup = pkgs.writeText "post-backup" (
      builtins.replaceStrings [ report ] [ "report.json" ] hook
    );
  }
  ''
    python3 -B ${./backup-exports.py} ${../scripts/prepare-backup-exports.py}
    touch "$out"
  ''
