{
  inputs,
  lib,
  pkgs,
}:
let
  restore =
    host: root:
    let
      backup = inputs.self.nixosConfigurations.${host}.config.services.restic.backups.offsite;
      filesFrom = pkgs.writeText "home-files-${host}" (
        lib.replaceStrings [ root ] [ "$TMPDIR${root}" ] (
          builtins.unsafeDiscardStringContext backup.dynamicFilesFrom
        )
      );
      excludes = pkgs.writeText "excludes-${host}" (lib.concatLines backup.exclude);
    in
    ''
      selector=${filesFrom}
      mkdir -p "$home/.t3/userdata" "$home/Documents" "$home/Pictures" "$home/Projects/nixpkgs"
      cp statev2.sqlite* "$home/.t3/userdata/"
      touch "$home/Projects/nixpkgs/untracked" "$home/Documents/keep"
      echo photo > "$home/Pictures/a photo"

      bash "$selector" > includes
      ${lib.optionalString (host == "epsilon") ''
        # Checkpoint after selection. The committed row must already be in the staged file.
        sqlite3 "$home/.t3/userdata/statev2.sqlite" 'PRAGMA wal_checkpoint(TRUNCATE)'
        if grep -F "$home/.t3/userdata/statev2.sqlite" includes; then exit 1; fi
      ''}
      sed "s|^/|$TMPDIR/|" ${excludes} > excludes
      restic backup --files-from=includes --exclude-file=excludes
      restic restore --verify latest --target restored-${host}

      restored="restored-${host}$home"
      cmp "$home/Pictures/a photo" "$restored/Pictures/a photo"
      test -f "$restored/Documents/keep"
      test ! -e "$restored/Projects/nixpkgs/untracked"
      db="restored-${host}${
        if host == "alpha" then "$home" else "$RUNTIME_DIRECTORY/home"
      }/.t3/userdata/statev2.sqlite"
      test "$(sqlite3 "$db" 'PRAGMA integrity_check')" = ok
      test "$(sqlite3 "$db" 'SELECT value FROM sample')" = committed
    '';
  snapshot = "/persist/.restic-home-snapshots/offsite";
in
pkgs.runCommandLocal "check-home-state-backup"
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
    PRAGMA wal_checkpoint(TRUNCATE);
    INSERT INTO sample VALUES ('committed');
    .shell cp live/statev2.sqlite live/statev2.sqlite-wal .
    SQL

    home="$TMPDIR${snapshot}/repparw"
    listings=.local/state/rclone/obsidian-bisync
    mkdir -p "$home/$listings" "$home/Documents/obsidian"
    echo baseline > "$home/Documents/obsidian/note"
    cp "$home/Documents/obsidian/note" "$home/$listings/vault.path1.lst"
    cp "$home/Documents/obsidian/note" "$home/$listings/vault.path2.lst"
    work=Projects/work/ecoportal/notes
    mkdir -p "$TMPDIR${snapshot}/containers/config" "$home/Documents/Memorias" "$home/$work"
    touch "$home/Documents/Memorias/private" "$home/Documents/db-shm"
    touch "$home/$work/keep.md" "$home/$work/.env.local"
    ${restore "alpha" snapshot}
    for side in 1 2; do
      cmp "$restored/Documents/obsidian/note" "$restored/$listings/vault.path$side.lst"
    done
    test ! -e "$restored/Documents/Memorias/private"
    test ! -e "$restored/Documents/db-shm"
    test -f "$restored/$work/keep.md"
    test ! -e "$restored/$work/.env.local"

    home="$TMPDIR/home/repparw"
    export RUNTIME_DIRECTORY="$TMPDIR/run/restic-backups-offsite"
    mkdir -p "$home/services" "$home/.ssh"
    touch "$home/services/state" "$home/.ssh/id_ecdsa"
    ${restore "epsilon" "/home/repparw"}
    test ! -e "$restored/services"
    test -f "$restored/.ssh/id_ecdsa"

    mv "$home/.t3/userdata/statev2.sqlite" "$home/other.db"
    ln -s "$home/other.db" "$home/.t3/userdata/statev2.sqlite"
    if bash "$selector"; then exit 1; fi
    rm "$home/.t3/userdata/statev2.sqlite"
    touch "$home/.t3/userdata/statev2.sqlite"
    if bash "$selector"; then exit 1; fi
    rm "$home/.t3/userdata/statev2.sqlite"
    bash "$selector" > includes
    if grep -F statev2.sqlite includes; then exit 1; fi

    mv "$home/.ssh" "$home/other"
    ln -s other "$home/.ssh"
    if bash "$selector"; then exit 1; fi
    touch "$out"
  ''
