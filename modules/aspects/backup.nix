{ den, ... }:
let
  schemaModule =
    { lib, ... }:
    {
      key = "modules/aspects/backup.nix#schema";

      options.modules.backup = {
        verifiedDrive = lib.mkEnableOption "verified Drive captures alongside direct Claro backups";
        liveHome = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Select home backup paths directly from the live home directory instead of a host-managed snapshot.";
        };
        retentionArgs = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [
            # Path lists vary with optional files. Keep named recovery checkpoints separate.
            "--group-by host,tags"
            "--keep-daily 7"
            "--keep-weekly 4"
            "--keep-monthly 12"
          ];
          description = "Restic forget arguments, applied only after a complete export and successful upload.";
        };
        requiredServiceDatabases = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "SQLite files relative to ~/services that must be snapshotted before publishing.";
        };
        exports = lib.mkOption {
          description = "Native export units run before the scheduled or manual offsite backup.";
          default = { };
          type = lib.types.attrsOf (
            lib.types.submodule {
              options = {
                unit = lib.mkOption {
                  type = lib.types.str;
                  description = "Systemd export unit to run before backup.";
                };
                machine = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Nspawn machine containing the export unit, or null for a host unit.";
                };
                statusFile = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Optional SQLite snapshot manifest validated after the unit finishes.";
                };
              };
            }
          );
        };
        paths = lib.mkOption {
          description = "Directories the offsite restic job covers on this host.";
          type = lib.types.listOf lib.types.str;
          default = [ ];
        };
        repository = lib.mkOption {
          description = ''
            Restic repository for the offsite job. Null falls back to the
            union-backed per-host path.
          '';
          type = lib.types.nullOr lib.types.str;
          default = null;
        };
        excludes = lib.mkOption {
          description = "Host-specific paths or globs excluded from the offsite backup.";
          type = lib.types.listOf lib.types.str;
          default = [ ];
        };
      };
    };
in
{
  den.aspects.backup = {
    includes = [ den.aspects.backup._.restic ];

    provides.schema.nixos = schemaModule;

    provides.home.homeManager =
      { lib, ... }:
      let
        homePaths =
          description:
          lib.mkOption {
            inherit description;
            type = lib.types.listOf (
              lib.types.addCheck (lib.types.strMatching "[^\r\n]+") (
                path: lib.path.subpath.isValid path && lib.path.subpath.components path != [ ]
              )
            );
            default = [ ];
            apply =
              paths: lib.unique (map (path: lib.concatStringsSep "/" (lib.path.subpath.components path)) paths);
          };
      in
      {
        options.home.backup = {
          requiredDirectories = homePaths "Home-relative directories that must exist and must not be symlinks.";
          paths = homePaths "Files and directories relative to the user's home for hosts with selective backups.";
          excludes = homePaths "Home-relative Restic exclusion patterns for hosts with selective backups.";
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
        exports = config.modules.backup.exports;
        mkExportReport = name: "/var/lib/backup-exports/${name}.json";
        mkPrepareExports =
          name:
          pkgs.writeShellApplication {
            name = "prepare-${name}-exports";
            runtimeInputs = [
              pkgs.python3
              pkgs.systemd
            ];
            text = ''
              exec python3 -P ${../scripts/prepare-backup-exports.py} ${pkgs.writeText "backup-exports.json" (builtins.toJSON exports)} ${mkExportReport name}
            '';
          };
        mkBackupHooks =
          name:
          let
            exportReport = mkExportReport name;
            promote = name == "offsite" && config.modules.backup.verifiedDrive;
            prepareExports = mkPrepareExports name;
            backup = config.services.restic.backups.${name};
            resticCommand = lib.escapeShellArgs (
              lib.optionals backup.inhibitsSleep [
                "${pkgs.systemd}/bin/systemd-inhibit"
                "--mode=block"
                "--who=restic"
                "--what=sleep"
                "--why=Scheduled backup offsite"
              ]
              ++ [ (lib.getExe backup.package) ]
              ++ lib.concatMap (option: [
                "-o"
                option
              ]) backup.extraOptions
            );
          in
          {
            path = lib.optional promote pkgs.sqlite;
            preStart = lib.mkMerge [
              (lib.mkIf (exports != { }) (lib.mkBefore "${lib.getExe prepareExports}\n"))
              (lib.mkAfter "${resticCommand} unlock\n")
            ];
            postStart = lib.mkIf (exports != { }) ''
              ${lib.getExe pkgs.python3} -P ${../scripts/prepare-backup-exports.py} --check ${exportReport}
              ${
                if promote then
                  ''
                    # A partial upload can leave a snapshot. Only promote this successful invocation.
                    set -o pipefail
                    pending="fleet-incomplete,run-''${INVOCATION_ID:?}"
                    id=$(${resticCommand} snapshots --json --tag "$pending" | ${lib.getExe pkgs.jq} -er 'select(length == 1) | .[0].id')
                    ${resticCommand} dump "$id" ${exportReport} | ${pkgs.diffutils}/bin/cmp - ${exportReport}
                    ${resticCommand} ls --json "$id" | ${lib.getExe pkgs.python3} -P ${../scripts/verify-backup-archive.py} \
                      ${lib.escapeShellArg exports.services.statusFile} "$RUNTIME_DIRECTORY/home"
                    ${resticCommand} tag --json --remove "$pending" --add fleet-complete "$id" \
                      | ${lib.getExe pkgs.jq} -es 'last | select(.changed_snapshots == 1)' >/dev/null
                  ''
                else
                  lib.optionalString (config.modules.backup.retentionArgs != [ ]) ''
                    ${resticCommand} unlock
                    ${resticCommand} forget --prune ${lib.concatStringsSep " " config.modules.backup.retentionArgs}
                  ''
              }
            '';
            serviceConfig = lib.mkIf (exports != { }) {
              RuntimeDirectoryMode = lib.mkIf promote "0700";
              StateDirectory = [ "backup-exports" ];
              StateDirectoryMode = "0700";
            };
          };
      in
      {
        # `key` in schemaModule deduplicates against the fleet-wide
        # den.aspects.backup._.schema include in defaults.
        imports = [ schemaModule ];

        config.assertions = [
          {
            assertion =
              config.modules.backup.verifiedDrive
              -> config.modules.backup.liveHome && (exports.services.statusFile or null) != null;
            message = "Verified Drive capture requires a live home and a staged service manifest.";
          }
        ];
        config.modules.persistence.directories = [
          {
            directory = "/var/lib/backup-exports";
            mode = "0700";
          }
          {
            directory = "/var/lib/host-recovery";
            mode = "0700";
          }
        ];
        config.systemd.services.restic-backups-offsite = mkBackupHooks "offsite";
        config.systemd.services.restic-backups-claro = lib.mkIf (config.services.restic.backups ? claro) (
          mkBackupHooks "claro"
        );
        config.services.restic.backups.offsite.paths = lib.mkIf (exports != { }) (
          lib.mkAfter [ (mkExportReport "offsite") ]
        );
      };

    provides.services.nixos =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        source = "${config.users.users.repparw.home}/services";
        state = "/var/lib/services-backup";
      in
      {
        modules.backup = {
          paths = [ state ];
          exports.services = {
            unit = "services-backup.service";
            statusFile = "${state}/current/manifest.json";
          };
        };
        systemd.services.services-backup = {
          description = "Stage service files and consistent SQLite snapshots for Restic";
          path = [ pkgs.sqlite ];
          serviceConfig = {
            Type = "oneshot";
            StateDirectory = "services-backup";
            StateDirectoryMode = "0700";
            UMask = "0077";
          };
          script = ''
            exec ${lib.getExe pkgs.python3} ${../scripts/backup}/backup_tree.py \
              ${lib.escapeShellArgs (
                [
                  source
                  state
                ]
                ++ config.modules.backup.requiredServiceDatabases
              )}
          '';
        };
      };

    provides.restic = {
      nixos =
        {
          config,
          pkgs,
          lib,
          options,
          ...
        }:
        let
          bcfg = config.modules.backup;
          repository =
            if bcfg.repository != null then
              bcfg.repository
            else
              "rclone:gd-crypt:restic/${config.networking.hostName}";
          hasHomeBackup = bcfg.liveHome && (options ? home-manager) && (config.home-manager.users ? repparw);
          home = config.users.users.repparw.home;
          homeBackup = config.home-manager.users.repparw.home.backup;
          liveHomeFilesFrom =
            verified:
            let
              sqlite = lib.optionals verified (builtins.filter (lib.hasSuffix ".sqlite") homeBackup.paths);
              raw = lib.concatMap (db: [
                db
                "${db}-wal"
                "${db}-journal"
                "${db}-shm"
              ]) sqlite;
            in
            import ../_home-backup.nix {
              inherit
                lib
                pkgs
                home
                sqlite
                ;
              inherit (homeBackup) requiredDirectories;
              paths = lib.subtractLists raw homeBackup.paths;
            };
          rcloneSecrets = [
            "rcloneDriveId"
            "rcloneDriveSecret"
            "rcloneDriveToken"
            "rcloneCrypt"
            "rcloneClarodrive"
            "rcloneClarodriveUser"
            "rcloneClarodriveUrl"
          ];
          mkResticBackup =
            {
              repository,
              onCalendar,
              verified ? false,
              extraPaths ? [ ],
            }:
            {
              inherit repository;
              passwordFile = config.sops.secrets.resticPassword.path;
              rcloneConfigFile = config.sops.templates."rclone.conf".path;
              initialize = !verified;
              inhibitsSleep = true;
              paths = bcfg.paths ++ extraPaths;
              dynamicFilesFrom = lib.mkIf hasHomeBackup (liveHomeFilesFrom verified);
              exclude = [
                "**/cache/**"
                "**/Cache/**"
                "**/Code Cache/**"
                "**/GPUCache/**"
                "**/DawnGraphiteCache/**"
                "**/DawnWebGPUCache/**"
                "**/ShaderCache/**"
                "**/CachedData/**"
                "**/Crashpad/**"
                "**/Service Worker/**"
              ]
              ++ bcfg.excludes;
              extraBackupArgs = [
                "--one-file-system"
              ]
              ++ lib.optional verified "--tag=fleet-incomplete,run-\${INVOCATION_ID}";
              extraOptions = [
                "rclone.program=${lib.getExe pkgs.rclone}"
                "rclone.connections=2"
              ];
              pruneOpts = lib.optionals (bcfg.exports == { }) bcfg.retentionArgs;
              checkOpts = [ "--read-data-subset=5%" ];
              timerConfig = {
                OnCalendar = onCalendar;
                RandomizedDelaySec = "15min";
                Persistent = true;
              };
            };
        in
        {
          modules.backup = {
            paths = [
              "/etc"
              "/boot"
              "/root"
              "/var/lib/nixos"
              "/var/lib/nixos-containers"
              "/var/lib/systemd/timers"
              "/var/lib/host-recovery"
            ]
            ++ lib.filter (path: lib.hasPrefix "/boot/" path) (
              lib.attrNames (
                lib.filterAttrs (
                  _: fs:
                  lib.elem fs.fsType [
                    "ext4"
                    "vfat"
                    "btrfs"
                    "xfs"
                  ]
                ) config.fileSystems
              )
            )
            ++ lib.optional config.services.traefik.enable "/var/lib/traefik";
            excludes = [
              "**/.cache/**"
              "**/node_modules/**"
              "**/.direnv/**"
              "**/__pycache__/**"
            ]
            ++ map (path: "/var/lib/nixos-containers/*/${path}") [
              "nix"
              "proc"
              "sys"
              "dev"
              "run"
              "tmp"
            ]
            ++ lib.optionals hasHomeBackup (map (suffix: "${home}/${suffix}") homeBackup.excludes);
          };

          systemd.tmpfiles.rules = [ "d /var/lib/host-recovery 0700 root root -" ];

          sops.secrets = {
            resticPassword = {
              sopsFile = ../../secrets/backup.sops.yaml;
            };
          }
          // lib.genAttrs rcloneSecrets (_: {
            sopsFile = ../../secrets/rclone.sops.yaml;
          });

          # System-level rclone config, rendered by sops at activation with
          # secret values substituted: rclone has no path indirection in
          # config values, so a static /etc conf referencing /run/secrets
          # paths is read literally and fails.
          sops.templates."rclone.conf" = {
            mode = "0400";
            content = ''
              [gdrive]
              type = drive
              scope = drive
              client_id = ${config.sops.placeholder.rcloneDriveId}
              client_secret = ${config.sops.placeholder.rcloneDriveSecret}
              token = ${config.sops.placeholder.rcloneDriveToken}

              [gd-crypt]
              type = crypt
              remote = gdrive:nixos-backups
              password = ${config.sops.placeholder.rcloneCrypt}

              [claro]
              type = webdav
              vendor = nextcloud
              url = ${config.sops.placeholder.rcloneClarodriveUrl}
              user = ${config.sops.placeholder.rcloneClarodriveUser}
              pass = ${config.sops.placeholder.rcloneClarodrive}
            '';
          };

          systemd.services.restic-backups-claro.after = [ "restic-backups-offsite.service" ];

          services.restic.backups = {
            offsite = mkResticBackup {
              inherit repository;
              verified = bcfg.verifiedDrive;
              onCalendar = "*-*-* 01:00:00";
            };
            claro = mkResticBackup {
              repository = "rclone:claro:restic/${config.networking.hostName}";
              onCalendar = "*-*-* 05:00:00";
              extraPaths = lib.optionals (bcfg.exports != { }) [ "/var/lib/backup-exports/claro.json" ];
            };
          };

          systemd.services.restic-size-report = {
            description = "Report offsite restic repository size to Discord";
            startAt = "Mon *-*-* 07:00:00";
            after = [ "network-online.target" ];
            wants = [ "network-online.target" ];
            path = [
              pkgs.rclone
              config.services.restic.backups.offsite.package
              pkgs.jq
              pkgs.gawk
            ];
            environment = {
              inherit (config.systemd.services.restic-backups-offsite.environment)
                RESTIC_REPOSITORY
                RESTIC_PASSWORD_FILE
                RCLONE_CONFIG
                ;
            };
            serviceConfig = {
              Type = "oneshot";
              TimeoutStartSec = "30min";
            };
            script =
              let
                discordNotify =
                  (import ../_services/lib.nix { inherit lib pkgs; }).mkDiscordNotify
                    config.modules.services.discordChannelId;
              in
              ''
                set -o pipefail
                snaps=$(restic snapshots --json | jq -e 'arrays | length')
                report="$snaps snapshots"
                if [[ $RESTIC_REPOSITORY == rclone:* ]]; then
                  size=$(rclone size "''${RESTIC_REPOSITORY#rclone:}" --json | jq -er '[.bytes, .count] | select(all(.[]; type == "number")) | @tsv')
                  report=$(awk -v snaps="$snaps" '{printf "%.1f GiB across %d snapshots (%s objects)", $1/1073741824, snaps, $2}' <<<"$size")
                fi
                ${lib.getExe discordNotify} post "*${config.networking.hostName}* offsite: $report" >/dev/null || true
              '';
          };

          systemd.timers.restic-size-report.timerConfig = {
            Persistent = true;
            RandomizedDelaySec = "10min";
          };
        };
    };
  };
  perSystem =
    { pkgs, ... }:
    {
      checks.service-backup =
        pkgs.runCommandLocal "service-backup"
          {
            nativeBuildInputs = [
              pkgs.python3
              pkgs.restic
              pkgs.sqlite
            ];
          }
          ''
            export PYTHONPATH=${../scripts/backup}
            python3 -B ${../_tests/service-backup.py}
            touch "$out"
          '';

      checks.backup-exports = import ../_tests/backup-exports.nix { inherit pkgs; };
    };
}
