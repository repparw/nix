{
  inputs,
  lib,
  pkgs,
}:
let
  checkJob =
    host: job:
    let
      backup = inputs.self.nixosConfigurations.${host}.config.services.restic.backups.${job};
      root = if host == "alpha" then "/persist/.restic-home-snapshots/${job}" else "/home";
      filesFrom = pkgs.writeText "home-files-${job}" (
        lib.replaceStrings [ root ] [ "$TMPDIR${root}" ] (
          builtins.unsafeDiscardStringContext backup.dynamicFilesFrom
        )
      );
      excludes = pkgs.writeText "excludes-${job}" (lib.concatLines backup.exclude);
    in
    ''
      rm -rf restored "$TMPDIR${root}/repparw"
      home="$TMPDIR${root}/repparw"
      mkdir -p "$home/Pictures" "$home/Documents/Memorias" "$home/.t3/userdata" "$TMPDIR${root}/containers/config"
      mkdir -p "$home/Projects/nixpkgs" "$home/services" "$home/.ssh"
      touch "$home/Projects/nixpkgs/untracked" "$home/services/state" "$home/.ssh/id_ecdsa"
      cp statev2.sqlite* "$home/.t3/userdata/"
      touch "$home/Documents/keep" "$home/Documents/Memorias/private" "$home/Documents/db-shm"
      echo photo > "$home/Pictures/a photo"

      bash ${filesFrom} > includes
      sed "s|^/|$TMPDIR/|" ${excludes} > excludes
      restic backup --files-from=includes --exclude-file=excludes
      restic restore --verify latest --target restored

      restored="restored$home"
      cmp "$home/Pictures/a photo" "$restored/Pictures/a photo"
      test -f "$restored/Documents/keep"
      test ! -e "$restored/Projects/nixpkgs/untracked"
      ${
        if host == "alpha" then
          ''
            test ! -e "$restored/Documents/Memorias/private"
            test ! -e "$restored/Documents/db-shm"
          ''
        else
          ''
            test ! -e "$restored/services"
            test -f "$restored/.ssh/id_ecdsa"
            mv "$home/.ssh" "$home/other"
            ln -s other "$home/.ssh"
            if bash ${filesFrom}; then exit 1; fi
          ''
      }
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
    ${checkJob "alpha" "offsite"}
    ${checkJob "alpha" "claro"}
    ${checkJob "epsilon" "offsite"}
    ${checkJob "pi" "claro"}
    touch "$out"
  ''
