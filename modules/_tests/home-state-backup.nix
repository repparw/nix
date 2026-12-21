{
  inputs,
  lib,
  pkgs,
}:
let
  backups = inputs.self.nixosConfigurations.alpha.config.services.restic.backups;
  snapshotRoot = "/persist/.restic-home-snapshots";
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
      mkdir -p "$home/Pictures" "$home/Documents/Memorias" "$home/.t3/userdata" "$home/Projects/work/ecoportal/notes" "$home/Projects/work/ecoportal/sandbox/tickets" "$snapshot/containers/config"
      cp statev2.sqlite* "$home/.t3/userdata/"
      touch "$home/Documents/keep" "$home/Documents/Memorias/private" "$home/Documents/db-shm"
      touch "$home/Projects/work/ecoportal/notes/keep.md" "$home/Projects/work/ecoportal/sandbox/tickets/t1" "$home/Projects/work/ecoportal/.env" "$home/Projects/work/ecoportal/.env.local"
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
      test -f "$restored/Projects/work/ecoportal/notes/keep.md"
      test ! -e "$restored/Projects/work/ecoportal/sandbox/tickets/t1"
      test ! -e "$restored/Projects/work/ecoportal/.env"
      test ! -e "$restored/Projects/work/ecoportal/.env.local"
      db="$restored/.t3/userdata/statev2.sqlite"
      test "$(sqlite3 -list -noheader "$db" 'SELECT value FROM sample')" = committed
    '';
in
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
