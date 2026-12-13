{ den, lib, ... }:
{
  den.aspects.nixos-services.provides.dmdl = {
    service-registry = {
      name = "dmdl";
      definition = {
        hostname = "dmdl";
        # Host-published port on Alpha. The container listens on 8080 (its
        # nginx); 8080 on Alpha loopback is taken by desktop Steam.
        port = 18080;
        auth = "one_factor";
        monitor = true;
        # permitAll in dmdl's SecurityConfig; exercises backend + SQLite
        # through nginx and is bypassed at Authelia for monitors only.
        healthcheck = "/api/auth/registration";
        backupRelativePath = "dmdl/backups";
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
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
        service = cfg.definitions.dmdl;
        stateDir = "${cfg.configDir}/dmdl";
        envFile = config.sops.secrets.dmdlRedisEnv.path;
        alphaAddress = cfg.hostAddresses.${config.networking.hostName};
        # repparw's uid is assigned dynamically (1000 on Alpha); the media
        # group gid is static. Fall back to the live Alpha ids.
        mediaUser = config.users.users.repparw;
        mediaGroup = config.users.groups.media;
        puid = if mediaUser.uid == null then 1000 else mediaUser.uid;
        pgid = if mediaGroup.gid == null then 900 else mediaGroup.gid;

        createBackup = pkgs.writeShellApplication {
          name = "dmdl-create-backup";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.gzip
            pkgs.python3
          ];
          text = ''
            set -euo pipefail
            backupDir=${lib.escapeShellArg service.backup.path}
            install -d -m 0755 "$backupDir"
            stage=$(mktemp -d "$backupDir/.stage.XXXXXXXX")
            trap 'rm -rf -- "$stage"' EXIT
            DMDL_SRC=${lib.escapeShellArg stateDir} DMDL_STAGE="$stage" \
              ${lib.getExe pkgs.python3} ${./dmdl/backup.py}
            test -s "$stage/dmdl.tar.gz"
            gzip --test "$stage/dmdl.tar.gz"
            chmod 0600 "$stage/dmdl.tar.gz"
            archive="$backupDir/dmdl-backup-$(date +%Y%m%dT%H%M%S).tar.gz"
            mv "$stage/dmdl.tar.gz" "$archive"
            test -s "$archive"
            echo "dmdl backup created: $(basename "$archive")"
          '';
        };
      in
      lib.mkMerge [
        {
          modules = {
            fleet-unit-state.retainedJobs = [ "dmdl-backup" ];
          }
          // lib.optionalAttrs (options ? modules.backup.exports) {
            backup.exports.dmdl.unit = "dmdl-backup.service";
          };

          sops.secrets.dmdlRedisEnv = {
            sopsFile = ../../../secrets/dmdl.sops.yaml;
            owner = "root";
            mode = "0400";
            restartUnits = [
              "podman-dmdl.service"
              "podman-dmdl-redis.service"
            ];
          };

          systemd.tmpfiles.rules = [
            "d ${stateDir} 0755 root root - -"
            "d ${stateDir}/redis 0755 999 999 - -"
            "d ${service.backup.path} 0755 root root - -"
          ];

          systemd.services.dmdl-podman-network = {
            description = "Podman network for dmdl and its Redis";
            before = [
              "podman-dmdl.service"
              "podman-dmdl-redis.service"
            ];
            wantedBy = [ "multi-user.target" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            script = ''
              ${pkgs.podman}/bin/podman network inspect dmdl-net >/dev/null 2>&1 \
                || ${pkgs.podman}/bin/podman network create dmdl-net
            '';
          };

          # The service registry derives the Authelia/Traefik route on the edge
          # from this definition, so the first-start registration page is only
          # reachable after Authelia one_factor (admins). The backend port is
          # published on loopback and the Tailscale address only, never LAN.
          virtualisation.podman.autoPrune = {
            enable = true;
            dates = "weekly";
          };

          virtualisation.oci-containers = {
            backend = "podman";
            containers = {
              dmdl-redis = {
                image = "redis:8.12.0-alpine";
                environmentFiles = [ envFile ];
                cmd = [
                  "sh"
                  "-c"
                  ''exec redis-server --requirepass "$DMDL_REDIS_PASSWORD" --appendonly yes''
                ];
                volumes = [ "${stateDir}/redis:/data" ];
                networks = [ "dmdl-net" ];
                extraOptions = [
                  "--health-cmd=redis-cli ping"
                  "--health-interval=5s"
                  "--health-timeout=3s"
                  "--health-retries=10"
                ];
                podman.sdnotify = "healthy";
              };

              dmdl = {
                # Pinned upstream release; bump deliberately, never float.
                image = "ghcr.io/ynixt/dmdl:1.1.0";
                environmentFiles = [ envFile ];
                environment = {
                  DMDL_REDIS_HOST = "dmdl-redis";
                  DMDL_SESSION_TIMEOUT = "30d";
                  # Downloaded files must belong to the media user/group so
                  # Jellyfin can manage the library, with group write.
                  DMDL_PUID = toString puid;
                  DMDL_PGID = toString pgid;
                  DMDL_UMASK = "002";
                };
                ports = [
                  "127.0.0.1:${toString service.port}:8080"
                  "${alphaAddress}:${toString service.port}:8080"
                ];
                volumes = [
                  # SQLite database and aria2 session/state.
                  "${stateDir}:/data"
                  # HDD media root (the aria2 staging folder /media/.dmdl
                  # lives on the same filesystem as movies/ and tv/), plus
                  # the external disk as a second destination tree.
                  "${cfg.dataDir}:/media"
                  "${cfg.externalDataDir}:/media/seagate"
                ];
                networks = [ "dmdl-net" ];
                dependsOn = [ "dmdl-redis" ];
                extraOptions = [ "--stop-timeout=30" ];
              };
            };
          };

          systemd.services.podman-dmdl-redis = {
            after = [ "dmdl-podman-network.service" ];
            requires = [ "dmdl-podman-network.service" ];
            unitConfig.RequiresMountsFor = stateDir;
            serviceConfig.TimeoutStartSec = lib.mkForce "10min";
          };

          systemd.services.podman-dmdl = {
            after = [
              "dmdl-podman-network.service"
              "home-containers-backup-dmdl.mount"
            ];
            requires = [
              "dmdl-podman-network.service"
              "home-containers-backup-dmdl.mount"
            ];
            unitConfig.RequiresMountsFor = [
              stateDir
              cfg.dataDir
              cfg.externalDataDir
            ];
            serviceConfig = {
              TimeoutStartSec = lib.mkForce "10min";
              TimeoutStopSec = lib.mkForce "60s";
              CPUQuota = "200%";
              IOWeight = 50;
              Nice = 10;
            };
          };
        }
        (servicesLib.mkBackupJob {
          name = "dmdl";
          description = "dmdl SQLite database and aria2 session";
          backupDir = service.backup.path;
          inherit createBackup;
          filePattern = "dmdl-backup-*.tar.gz";
        })
      ];
  };

  perSystem =
    { pkgs, ... }:
    {
      checks.dmdl-backup =
        pkgs.runCommand "check-dmdl-backup"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            PYTHONDONTWRITEBYTECODE=1 python3 ${./dmdl/test_backup.py} ${./dmdl/backup.py}
            touch "$out"
          '';
    };
}
