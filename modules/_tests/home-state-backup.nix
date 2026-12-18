{
  inputs,
  lib,
  pkgs,
}:
let
  alpha = inputs.self.nixosConfigurations.alpha.config;
  pi = inputs.self.nixosConfigurations.pi.config;
  epsilon = inputs.self.nixosConfigurations.epsilon.config;
  backups = alpha.services.restic.backups;
  snapshotRoot = "/persist/.restic-home-snapshots";
  hasHomePaths =
    hostConfig: required:
    lib.all (path: lib.elem path hostConfig.home-manager.users.repparw.home.backup.paths) required;
  noBackupMounts =
    hostConfig:
    !(lib.any (path: lib.hasPrefix "/home/containers/backup" path) (
      lib.attrNames hostConfig.fileSystems
    ));
  fleetSelectionValid =
    hasHomePaths alpha [
      "Documents"
      "Pictures"
      ".ssh"
    ]
    && hasHomePaths pi [
      "Documents"
      "Pictures"
      ".ssh"
      "services"
    ]
    && hasHomePaths epsilon [
      "Documents"
      "Pictures"
      ".ssh"
      "services"
    ]
    && lib.elem "/home/containers/config" pi.services.restic.backups.offsite.paths
    && lib.elem "/home/containers/config" epsilon.services.restic.backups.offsite.paths
    && lib.hasInfix "${snapshotRoot}/offsite/containers/config" backups.offsite.dynamicFilesFrom
    && noBackupMounts alpha
    && noBackupMounts pi
    && noBackupMounts epsilon;
  checkJob =
    job:
    let
      backup = backups.${job};
      filesFrom = pkgs.writeText "home-files-${job}" (
        lib.replaceStrings [ snapshotRoot ] [ "$TMPDIR${snapshotRoot}" ] (
          builtins.unsafeDiscardStringContext backup.dynamicFilesFrom
        )
      );
      excludes = pkgs.writeText "excludes-${job}" (lib.concatLines backup.exclude);
    in
    ''
      snapshot="$TMPDIR${snapshotRoot}/${job}"
      home="$snapshot/repparw"
      mkdir -p "$home/Pictures" "$home/Documents/Memorias" "$home/.t3/userdata" "$snapshot/containers/config"
      cp statev2.sqlite* "$home/.t3/userdata/"
      touch "$home/Documents/keep" "$home/Documents/Memorias/private" "$home/Documents/db-shm"
      echo photo > "$home/Pictures/a photo"

      bash ${filesFrom} > includes
      sed "s|^${snapshotRoot}|$TMPDIR${snapshotRoot}|" ${excludes} > excludes
      restic backup --files-from=includes --exclude-file=excludes
      restic restore --verify latest --target restored

      restored="restored$home"
      cmp "$home/Pictures/a photo" "$restored/Pictures/a photo"
      test -f "$restored/Documents/keep"
      test ! -e "$restored/Documents/Memorias/private"
      test ! -e "$restored/Documents/db-shm"
      db="$restored/.t3/userdata/statev2.sqlite"
      test "$(sqlite3 -list -noheader "$db" 'SELECT value FROM sample')" = committed
    '';
in
assert fleetSelectionValid;
pkgs.runCommand "check-home-state-backup"
  {
    nativeBuildInputs = [
      pkgs.restic
      pkgs.sqlite
    ];
  }
  ''
    export RESTIC_REPOSITORY="$TMPDIR/repo" RESTIC_PASSWORD=fixture
    export RESTIC_CACHE_DIR="$TMPDIR/cache"
    restic init
    # Copy while the connection is open so only the WAL contains the commit.
    mkdir live
    sqlite3 live/statev2.sqlite <<'SQL'
    PRAGMA journal_mode=WAL;
    CREATE TABLE sample(value);
    INSERT INTO sample VALUES ('committed');
    .shell cp live/statev2.sqlite live/statev2.sqlite-wal .
    SQL
    ${lib.concatMapStrings checkJob [
      "offsite"
      "claro"
    ]}
    touch "$out"
  ''
