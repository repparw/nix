{ den, ... }:
{
  den.aspects.nixos-services.provides.wealthfolio = {
    service-registry = {
      name = "wealthfolio";
      definition = {
        hostname = "finance";
        port = 18089;
        auth = "two_factor";
        monitor = true;
      };
    };

    nixos =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        cfg = config.modules.services;
        service = cfg.definitions.wealthfolio;
        edgeAddress = cfg.hostAddresses.${cfg.publicEdgeHost};
        localPort = 18088;
        keyFile = config.sops.secrets.wealthfolioKey.path;
        backupDir = "/var/lib/wealthfolio-backup/current";
      in
      {
        sops.secrets.wealthfolioKey = {
          sopsFile = ../../../secrets/wealthfolio-alpha.sops.yaml;
          owner = "root";
          mode = "0400";
          restartUnits = [ "wealthfolio.service" ];
        };

        services.wealthfolio = {
          enable = true;
          address = "127.0.0.1";
          port = localPort;
          openFirewall = false;
          secretKeyFile = keyFile;
          authRequired = false;
          corsAllowOrigins = "https://${service.hostname}.${cfg.domain}";
          cookieSecure = "true";
        };

        # The upstream server refuses unauthenticated non-loopback listeners.
        # The separate socket is reachable only from the authenticated edge.
        systemd.services.wealthfolio.environment = {
          TZ = "UTC";
          WF_MCP_ENABLED = "true";
        };
        systemd.sockets.wealthfolio-edge = {
          wantedBy = [ "sockets.target" ];
          socketConfig = {
            ListenStream = "${cfg.hostAddresses.${cfg.hostName}}:${toString service.port}";
            FreeBind = true;
          };
        };
        systemd.services.wealthfolio-edge = {
          requires = [ "wealthfolio.service" ];
          after = [ "wealthfolio.service" ];
          serviceConfig = {
            ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString localPort}";
            DynamicUser = true;
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
          };
        };

        # tailscale0 is otherwise trusted by the host firewall. Use a separate
        # base chain so an accept in another input chain cannot bypass this.
        networking.nftables.tables.wealthfolio-edge = {
          family = "inet";
          content = ''
            chain input {
              type filter hook input priority filter - 5; policy accept;
              iifname "tailscale0" ip saddr ${edgeAddress} ip daddr ${
                cfg.hostAddresses.${cfg.hostName}
              } tcp dport ${toString service.port} accept
              tcp dport ${toString service.port} counter drop
            }
          '';
        };

        # Snapshot every profile SQLite database online (VACUUM INTO + quick_check)
        # alongside the profile registry, secrets vault, and encryption key.
        # Publish one archive under Alpha's Restic staging lock with zero downtime.
        modules.backup = {
          paths = [ backupDir ];
          exports.wealthfolio = {
            unit = "wealthfolio-backup.service";
            path = backupDir;
            pattern = "wealthfolio.tar";
          };
        };

        modules.fleet-unit-state.retainedJobs = [ "wealthfolio-backup" ];

        systemd.services.wealthfolio-backup = {
          description = "Create consistent online Wealthfolio backup";
          path = with pkgs; [
            coreutils
            python3
            systemd
            util-linux
          ];
          unitConfig.RequiresMountsFor = "/run/home-state-backup";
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
            exec 9>/run/home-state-backup/.stage.lock
            flock -x 9
            mv -f "$stage/wealthfolio.tar" ${lib.escapeShellArg backupDir}/wealthfolio.tar
          '';
        };
      };
  };
}
