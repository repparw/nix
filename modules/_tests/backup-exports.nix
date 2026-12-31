{ pkgs }:
let
  # Render the same promotion hook as the service, using a disposable local repository.
  machine = pkgs.nixos {
    imports = [
      (import ../aspects/backup.nix { den = null; }).den.aspects.backup.nixos
      (import ../aspects/persistence.nix { inputs = { }; }).den.aspects.persistence.provides.schema.nixos
    ];
    modules.backup.verifiedDrive = true;
    modules.backup.exports.app = [ "true" ];
    services.restic.backups = pkgs.lib.genAttrs [ "offsite" "claro" ] (job: {
      repository = "/var/lib/test-repo-${job}";
      passwordFile = "/unused";
    });
    system.stateVersion = "26.05";
  };
  hook = machine.config.systemd.services.restic-backups-offsite.postStart;
  job = machine.config.services.restic.backups.offsite;
  report = builtins.head job.paths;
in
assert job.pruneOpts == [ ];
pkgs.runCommandLocal "backup-exports"
  {
    nativeBuildInputs = [
      pkgs.python3
      pkgs.restic
      pkgs.jq
      pkgs.rclone
    ];
    PREPARE = ../scripts/prepare-backup-exports.py;
    PENDING_TAG = builtins.head job.extraBackupArgs;
    POST_BACKUP = pkgs.writeText "post-backup" (
      builtins.replaceStrings [ report ] [ "report.json" ] hook
    );
  }
  ''
    python3 -B ${./backup-exports.py} "$PREPARE"

    # Each fixture owns its temporary repositories. Reap both even if one fails.
    bash ${./restic-copy.sh} ${../scripts/backup/copy.sh} &
    local_pid=$!
    status=0
    bash ${./restic-rclone.sh} ${../scripts/backup/copy.sh} || status=$?
    wait "$local_pid" || status=$?
    if (( status != 0 )); then exit "$status"; fi
    touch "$out"
  ''
