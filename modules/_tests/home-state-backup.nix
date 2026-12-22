{
  inputs,
  lib,
  pkgs,
}:
let
  backup = inputs.self.nixosConfigurations.alpha.config.services.restic.backups.offsite;
  root = "/persist/.restic-home-snapshots/offsite";
  filesFrom = pkgs.writeText "home-files" (
    lib.replaceStrings [ root ] [ "$TMPDIR${root}" ] (
      builtins.unsafeDiscardStringContext backup.dynamicFilesFrom
    )
  );
  excludes = pkgs.writeText "excludes" (lib.concatLines backup.exclude);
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

    home="$TMPDIR${root}/repparw"
    work=Projects/work/ecoportal/notes
    mkdir -p "$home/Pictures" "$home/Documents/Memorias" "$home/.t3/userdata" "$TMPDIR${root}/containers/config" "$home/$work"
    touch "$home/Documents/keep" "$home/Documents/Memorias/private" "$home/Documents/db-shm"
    touch "$home/$work/keep.md" "$home/$work/.env.local"
    echo photo > "$home/Pictures/a photo"

    # Copy while the connection is open so only the WAL contains the commit.
    mkdir live
    sqlite3 live/statev2.sqlite <<'SQL'
    PRAGMA journal_mode=WAL;
    CREATE TABLE sample(value);
    INSERT INTO sample VALUES ('committed');
    .shell cp live/statev2.sqlite live/statev2.sqlite-wal .
    SQL
    cp statev2.sqlite* "$home/.t3/userdata/"

    bash ${filesFrom} > includes
    sed "s|^/|$TMPDIR/|" ${excludes} > excludes
    restic backup --files-from=includes --exclude-file=excludes
    restic restore --verify latest --target restored

    restored="restored$home"
    cmp "$home/Pictures/a photo" "$restored/Pictures/a photo"
    test -f "$restored/Documents/keep"
    test ! -e "$restored/Documents/Memorias/private"
    test ! -e "$restored/Documents/db-shm"
    test -f "$restored/$work/keep.md"
    test ! -e "$restored/$work/.env.local"
    db="$restored/.t3/userdata/statev2.sqlite"
    test "$(sqlite3 "$db" 'SELECT value FROM sample')" = committed
    touch "$out"
  ''
