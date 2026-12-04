{ den, ... }:
{
  den.aspects.nixos-services.provides.wealthfolio = {
    service-registry = {
      name = "wealthfolio";
      definition = {
        hostname = "portfolio";
        port = 18089;
        auth = "two_factor";
        monitor = true;
      };
    };

    nixos =
      {
        config,
        lib,
        options,
        pkgs,
        ...
      }:
      let
        cfg = config.modules.services;
        service = cfg.definitions.wealthfolio;
        keyFile = config.sops.secrets.wealthfolioKey.path;
        backupDir = "/var/lib/wealthfolio-backup/current";
      in
      {
        sops.secrets.wealthfolioKey = {
          sopsFile = ../../../secrets/wealthfolio.sops.yaml;
          owner = "root";
          mode = "0400";
          restartUnits = [ "wealthfolio.service" ];
        };

        services.wealthfolio = {
          enable = true;
          address = "127.0.0.1";
          port = service.port;
          openFirewall = false;
          secretKeyFile = keyFile;
          authRequired = false;
          corsAllowOrigins = "https://${service.hostname}.${cfg.domain}";
          cookieSecure = "true";
        };

        systemd.services.wealthfolio.unitConfig.RequiresMountsFor = "/var/lib/private/wealthfolio";
        systemd.services.wealthfolio.environment = {
          TZ = "UTC";
          WF_MCP_ENABLED = "true";
        };
        environment.persistence."/persist".directories = [
          {
            directory = "/var/lib/private/wealthfolio";
            mode = "0700";
          }
        ];

        # Snapshot every profile SQLite database online (VACUUM INTO + quick_check)
        # alongside the profile registry, secrets vault, and encryption key.
        # Publish the complete archive atomically.
        modules = {
          fleet-unit-state.retainedJobs = [ "wealthfolio-backup" ];
        }
        // lib.optionalAttrs (options ? modules.backup.paths && options ? modules.backup.exports) {
          backup = {
            paths = [ backupDir ];
            exports.wealthfolio = {
              unit = "wealthfolio-backup.service";
              path = backupDir;
              pattern = "wealthfolio.tar";
            };
          };
        };

        systemd.services.wealthfolio-backup = {
          description = "Create consistent online Wealthfolio backup";
          path = with pkgs; [
            coreutils
            python3
            systemd
          ];
          serviceConfig = {
            Type = "oneshot";
            StateDirectory = "wealthfolio-backup";
            StateDirectoryMode = "0700";
            UMask = "0077";
            TimeoutStartSec = "infinity";
          };
          script = ''
            set -euo pipefail
            systemctl is-active --quiet wealthfolio.service
            stage=$(mktemp -d /var/lib/wealthfolio-backup/stage.XXXXXXXX)
            cleanup() {
              rm -rf -- "$stage"
            }
            trap cleanup EXIT

            export WF_SRC="/var/lib/wealthfolio"
            export WF_KEY=${lib.escapeShellArg keyFile}
            export WF_STAGE="$stage"
            python3 - << 'PY'
            import os
            import shutil
            import sqlite3
            import tarfile
            from pathlib import Path

            MAGIC = b"SQLite format 3\0"
            src = Path(os.environ["WF_SRC"]).resolve(strict=True)
            key = Path(os.environ["WF_KEY"])
            stage = Path(os.environ["WF_STAGE"])
            data_stage = stage / "data"
            data_stage.mkdir(mode=0o700)

            if not (src / "profiles.json").is_file():
                raise RuntimeError(f"missing profile registry: {src / 'profiles.json'}")
            if not key.is_file() or key.stat().st_size == 0:
                raise RuntimeError(f"missing or empty encryption key: {key}")

            db_count = 0
            for root, dirs, files in os.walk(src):
                rel_root = Path(root).relative_to(src)
                dirs[:] = [d for d in dirs if d not in ("scratch", "backups")]
                (data_stage / rel_root).mkdir(parents=True, exist_ok=True)
                for name in files:
                    if name.endswith(("-wal", "-shm", "-journal")):
                        continue
                    src_file = Path(root) / name
                    dst_file = data_stage / rel_root / name
                    if name.endswith(".db"):
                        with src_file.open("rb") as fh:
                            if fh.read(16) != MAGIC:
                                raise RuntimeError(
                                    f"unsupported non-plaintext SQLite database (SQLCipher?): {src_file}"
                                )
                        conn = sqlite3.connect(f"file:{src_file}?mode=ro", uri=True, timeout=30)
                        try:
                            escaped = str(dst_file).replace(chr(39), chr(39) * 2)
                            conn.execute(f"VACUUM INTO '{escaped}'")
                        finally:
                            conn.close()
                        chk = sqlite3.connect(f"file:{dst_file}?mode=ro&immutable=1", uri=True)
                        try:
                            if chk.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                                raise RuntimeError(f"SQLite quick_check failed: {dst_file}")
                        finally:
                            chk.close()
                        db_count += 1
                    else:
                        shutil.copy2(src_file, dst_file)

            if db_count == 0:
                raise RuntimeError(f"no SQLite databases found under {src}")

            key_stage = stage / "secret-key"
            shutil.copyfile(key, key_stage)
            os.chmod(key_stage, 0o400)

            archive = stage / "wealthfolio.tar"
            with tarfile.open(archive, "w") as tf:
                tf.add(data_stage, arcname="data")
                tf.add(key_stage, arcname="secret-key")
            PY

            test -s "$stage/wealthfolio.tar"
            mkdir -p ${lib.escapeShellArg backupDir}
            mv -f "$stage/wealthfolio.tar" ${lib.escapeShellArg backupDir}/wealthfolio.tar
          '';
        };
      };
  };
}
