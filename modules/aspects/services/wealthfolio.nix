{ ... }:
{
  den.aspects.nixos-services.provides.wealthfolio = {
    service-registry = {
      name = "wealthfolio";
      definition = {
        hostname = "portfolio";
        port = 18089;
        auth = "two_factor";
        monitor = true;
        healthcheck = "/api/v1/auth/status";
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
          sopsFile = ../../../secrets + "/${config.networking.hostName}/wealthfolio.sops.yaml";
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
        # Snapshot every profile SQLite database online (VACUUM INTO + quick_check)
        # alongside the profile registry, secrets vault, and encryption key.
        # Publish the complete archive atomically.
        modules = {
          persistence.directories = [
            {
              directory = "/var/lib/private/wealthfolio";
              mode = "0700";
            }
          ];
        }
        // lib.optionalAttrs (options ? modules.backup.paths && options ? modules.backup.exports) {
          backup = {
            paths = [ backupDir ];
            exports.wealthfolio = {
              unit = "wealthfolio-backup.service";
            };
          };
        };

        systemd.services.wealthfolio-backup = {
          description = "Create consistent online Wealthfolio backup";
          path = with pkgs; [
            coreutils
            python3
            sqlite
            systemd
          ];
          serviceConfig = {
            Type = "oneshot";
            StateDirectory = "wealthfolio-backup";
            StateDirectoryMode = "0700";
            UMask = "0077";
            TimeoutStartSec = "15min";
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
            PYTHONPATH=${../../scripts/backup} python3 -P ${./wealthfolio/backup.py}

            test -s "$stage/wealthfolio.tar"
            mkdir -p ${lib.escapeShellArg backupDir}
            mv -f "$stage/wealthfolio.tar" ${lib.escapeShellArg backupDir}/wealthfolio.tar
          '';
        };
      };
  };

  perSystem = { pkgs, ... }: {
    checks.wealthfolio-backup =
      pkgs.runCommandLocal "wealthfolio-backup"
        {
          nativeBuildInputs = [
            pkgs.python3
            pkgs.sqlite
          ];
        }
        ''
          export PYTHONPATH=${../../scripts/backup}
          PYTHONDONTWRITEBYTECODE=1 python3 ${./wealthfolio/test_backup.py} ${./wealthfolio/backup.py}
          touch "$out"
        '';
  };
}
