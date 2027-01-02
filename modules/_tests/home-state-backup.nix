{
  inputs,
  lib,
  pkgs,
}:
let
  restore =
    host: root: exports:
    let
      backup = inputs.self.nixosConfigurations.${host}.config.services.restic.backups.offsite;
      filesFrom = pkgs.writeText "home-files-${host}" (
        lib.replaceStrings
          [ "${root}/repparw" "${root}/containers" ]
          [ "$TMPDIR${root}/repparw" "$TMPDIR${root}/containers" ]
          (builtins.unsafeDiscardStringContext backup.dynamicFilesFrom)
      );
      excludes = pkgs.writeText "excludes-${host}" (lib.concatLines backup.exclude);
    in
    ''
      selector=${filesFrom}
      mkdir -p "$home/.t3/userdata" "$home/Documents" "$home/Pictures" "$home/Projects/nixpkgs"
      cp statev2.sqlite* "$home/.t3/userdata/"
      touch "$home/Projects/nixpkgs/untracked" "$home/Documents/keep"
      echo photo > "$home/Pictures/a photo"

      # Check path selection here. The service checks validate the archive contents.
      identity=/etc/sops/age/keys.txt
      fixtures=("$identity" ${lib.escapeShellArgs exports})
      for file in "''${fixtures[@]}"; do
        install -Dm600 /dev/null "$TMPDIR$file"
        echo "${host} $file" > "$TMPDIR$file"
      done
      export RUNTIME_DIRECTORY="$TMPDIR/stage"
      bash "$selector" > includes
      for path in ${lib.escapeShellArgs backup.paths}; do
        if [[ -e "$TMPDIR$path" ]]; then echo "$TMPDIR$path" >> includes; fi
      done
      sed "s|^/|$TMPDIR/|" ${excludes} > excludes
      restic backup --json --host ${host} --files-from=includes --exclude-file=excludes > backup.json
      id=$(jq -er 'select(.message_type == "summary") | .snapshot_id' backup.json)
      restic restore --verify "$id" --target restored-${host}
      for file in "''${fixtures[@]}"; do
        cmp "$TMPDIR$file" "restored-${host}$TMPDIR$file"
        rm "$TMPDIR$file"
      done
      test "$(stat -c %a "restored-${host}$TMPDIR$identity")" = 600

      restored="restored-${host}$home"
      cmp "$home/Pictures/a photo" "$restored/Pictures/a photo"
      test -f "$restored/Documents/keep"
      test ! -e "$restored/Projects/nixpkgs/untracked"
      db="$restored/.t3/userdata/statev2.sqlite"
      ${lib.optionalString (host != "alpha") ''
        test ! -e "$RUNTIME_DIRECTORY/home/.t3/userdata/statev2.sqlite-wal"
        test ! -e "$RUNTIME_DIRECTORY/home/.t3/userdata/statev2.sqlite-shm"
        test ! -e "$db"
        test ! -e "$db-wal"
        db="restored-${host}$RUNTIME_DIRECTORY/home/.t3/userdata/statev2.sqlite"
        test ! -e "$db-wal"
      ''}
      test "$(sqlite3 "$db" 'SELECT value FROM sample')" = committed
    '';
  alphaStart =
    inputs.self.nixosConfigurations.alpha.config.systemd.services.restic-backups-offsite.preStart;
  snapshot = "/persist/.restic-home-snapshots/offsite";
in
# The export report must describe the data included in the frozen home.
assert builtins.match ".*prepare-backup-exports[.]py.*-backupPrepareCommand.*" alphaStart != null;
pkgs.runCommandLocal "check-home-state-backup"
  {
    nativeBuildInputs = [
      pkgs.jq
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

    home="$TMPDIR${snapshot}/repparw"
    work=Projects/work/ecoportal/notes
    mkdir -p "$TMPDIR${snapshot}/containers/config" "$home/Documents/Memorias" "$home/$work"
    touch "$home/Documents/Memorias/private" "$home/Documents/db-shm"
    touch "$home/$work/keep.md" "$home/$work/.env.local"
    listings=.local/state/rclone/obsidian-bisync
    mkdir -p "$home/Documents/obsidian" "$home/$listings"
    echo baseline > "$home/Documents/obsidian/note"
    cp "$home/Documents/obsidian/note" "$home/$listings/vault.path1.lst"
    cp "$home/Documents/obsidian/note" "$home/$listings/vault.path2.lst"
    ${restore "alpha" snapshot [
      "${snapshot}/containers/config/jellyfin/data/backups/jellyfin-backup-fixture.zip"
    ]}
    test ! -e "$restored/Documents/Memorias/private"
    test ! -e "$restored/Documents/db-shm"
    test -f "$restored/$work/keep.md"
    test ! -e "$restored/$work/.env.local"
    for side in 1 2; do
      cmp "$restored/Documents/obsidian/note" "$restored/$listings/vault.path$side.lst"
    done

    home="$TMPDIR/home/repparw"
    mkdir -p "$home/services" "$home/.ssh"
    touch "$home/services/state" "$home/.ssh/id_ecdsa"
    ${restore "epsilon" "/home" [
      "/home/containers/config/miniflux/miniflux-backup-fixture.sql.gz"
      "/home/containers/config/paper/export/manifest.json"
      "/var/lib/wealthfolio-backup/current/wealthfolio.tar"
    ]}
    test ! -e "$restored/services"
    test -f "$restored/.ssh/id_ecdsa"

    ${restore "pi" "/home" [ ]}
    db="$home/.t3/userdata/statev2.sqlite"
    mv "$db" "$db.real"
    ln -s "$db.real" "$db"
    if bash "$selector"; then exit 1; fi
    rm "$db"
    echo corrupted > "$db"
    if bash "$selector"; then exit 1; fi
    rm "$db"
    mv "$home/.ssh" "$home/other"
    ln -s other "$home/.ssh"
    if bash "$selector"; then exit 1; fi
    touch "$out"
  ''
