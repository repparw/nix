{
  den,
  lib,
  ...
}:
{
  den.aspects.nixos-services.provides.jellyfin = {
    service-registry = {
      name = "jellyfin";
      definition = {
        hostname = "jellyfin";
        port = 8096;
        auth = "bypass";
        container = true;
        monitor = true;
        lanEdge = true;
        healthcheck = "/health";
        backupRelativePath = "jellyfin/data/backups";
      };
    };

    nixos =
      {
        config,
        options,
        pkgs,
        ...
      }:
      let
        cfg = config.modules.services;
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
        service = cfg.definitions.jellyfin;
        jellyfinBackupKeyFile = config.sops.secrets.jellyfinBackupKey.path;

        createBackup = pkgs.writeShellApplication {
          name = "jellyfin-create-backup";
          runtimeInputs = [
            pkgs.curl
            pkgs.jq
            pkgs.coreutils
          ];
          text = ''
            set -euo pipefail
            key_file=${lib.escapeShellArg jellyfinBackupKeyFile}
            if [ -n "''${JELLYFIN_BACKUP_KEY_FILE:-}" ]; then
              key_file="$JELLYFIN_BACKUP_KEY_FILE"
            fi
            key=$(cat "$key_file")
            key="''${key%$'\r'}"
            if [ -z "$key" ]; then
              echo "jellyfin-create-backup: backup key is empty" >&2
              exit 1
            fi
            case "$key" in
              *$'\n'* | *$'\r'*)
                echo "jellyfin-create-backup: backup key contains invalid control characters" >&2
                exit 1
                ;;
            esac
            escaped_key=''${key//\\/\\\\}
            escaped_key=''${escaped_key//\"/\\\"}
            response=$(curl -fsS -X POST \
              --config <(printf 'header = "Authorization: MediaBrowser Client=Backup, Device=JellyfinBackup, DeviceId=jellyfin-backup, Version=1, Token=%s"\n' "$escaped_key") \
              -H "Content-Type: application/json" \
              -d '{}' \
              ${servicesLib.serviceUrl cfg config "jellyfin"}/Backup/Create)
            path=$(jq -er '.Path | strings | select(length > 0)' <<< "$response")
            filename=$(basename "$path")
            case "$filename" in
              jellyfin-backup-*.zip) ;;
              *) echo "unexpected Jellyfin backup response" >&2; exit 1 ;;
            esac
            backup_dir=${lib.escapeShellArg service.backup.path}
            if [ -n "''${JELLYFIN_BACKUP_DIR:-}" ]; then
              backup_dir="$JELLYFIN_BACKUP_DIR"
            fi
            archive="$backup_dir/$filename"
            test -s "$archive"
            echo "native Jellyfin backup created: $filename"
          '';
        };
      in
      {
        config = lib.mkMerge [
          {
            modules = lib.optionalAttrs (options ? modules.backup.exports) {
              backup.exports.jellyfin = {
                unit = "jellyfin-backup.service";
              };
            };

            sops.secrets.jellyfinBackupKey = {
              sopsFile = ../../../secrets/jellyfin.sops.yaml;
              owner = "root";
              mode = "0400";
            };

            containers.jellyfin = servicesLib.mkContainer {
              inherit cfg;
              name = "jellyfin";
              privateUsers = "pick";
              forwardPorts = [
                {
                  protocol = "tcp";
                  hostPort = 8096;
                  containerPort = 8096;
                }
              ];
              bindMounts = {
                "/var/lib/jellyfin" = {
                  hostPath = "${cfg.configDir}/jellyfin";
                  isReadOnly = false;
                };
                "/data" = {
                  hostPath = cfg.mediaPortalDir;
                  isReadOnly = false;
                };
                # allowedDevices only sets cgroup policy; without this bind
                # mount no /dev/dri nodes exist inside the container.
                "/dev/dri" = {
                  hostPath = "/dev/dri";
                  isReadOnly = true;
                };
              };
              allowedDevices = [
                {
                  node = "/dev/dri/renderD128";
                  modifier = "rwm";
                }
                {
                  node = "/dev/dri/card0";
                  modifier = "rwm";
                }
                {
                  # DRM card numbering can shift across boots/kernel updates.
                  node = "/dev/dri/card1";
                  modifier = "rwm";
                }
              ];
              extraConfig = {
                services.jellyfin = {
                  enable = true;
                  openFirewall = true;
                };

                hardware.graphics = {
                  enable = true;
                };

                users.users.jellyfin.extraGroups = [
                  "video"
                  "render"
                ];
              };
            };

            systemd.services."container@jellyfin".serviceConfig = {
              CPUQuota = "100%";
              CPUWeight = 20;
              IOWeight = 50;
              Nice = 10;
            };
          }
          (servicesLib.mkBackupJob {
            name = "jellyfin";
            description = "jellyfin backup via native API";
            backupDir = service.backup.path;
            inherit createBackup;
            filePattern = "jellyfin-backup-*.zip";
          })
        ];
      };
  };
}
