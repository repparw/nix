{ den, ... }:
let
  jobs = [
    "offsite"
    "claro"
  ];
  directoryExcludes = map (name: "**/${name}/**") (
    builtins.fromJSON (builtins.readFile ../scripts/backup/excluded-directories.json)
  );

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
            "--keep-tag pre-migration"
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
          description = "Commands that must succeed for an offsite snapshot to be complete.";
          default = { };
          type = lib.types.attrsOf (lib.types.nonEmptyListOf lib.types.str);
        };
        paths = lib.mkOption {
          description = "Directories the offsite restic job covers on this host.";
          type = lib.types.listOf lib.types.str;
          default = [ ];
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
          sqlite = homePaths "Optional SQLite databases relative to the user’s home.";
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
        serviceHome = lib.escapeShellArg "${config.users.users.repparw.home}/services";
        verified = job: job == "offsite" && config.modules.backup.verifiedDrive;
        report = job: "/var/lib/backup-exports/${job}.json";
        prepare = "${lib.getExe pkgs.python3} -P ${../scripts/prepare-backup-exports.py}";
        declarations = pkgs.writeText "backup-exports.json" (builtins.toJSON exports);
        hooks =
          job:
          let
            exportReport = report job;
            backup = config.services.restic.backups.${job};
            inhibit = lib.optionalString backup.inhibitsSleep "systemd-inhibit --what=sleep ";
            options = lib.concatMapStrings (arg: " -o ${lib.escapeShellArg arg}") backup.extraOptions;
            resticCommand = "${inhibit}${lib.getExe backup.package}${options} --retry-lock=2h";
          in
          {
            path = [
              pkgs.sqlite
              pkgs.systemd
            ];
            # Freeze Alpha's home only after Jellyfin has published its archive.
            preStart = lib.mkMerge [
              (lib.mkBefore "${prepare} ${declarations} ${exportReport}\n")
              (lib.mkAfter "${resticCommand} unlock\n")
            ];
            postStart = ''
              ${lib.getExe pkgs.jq} -es 'length == 1 and .[0].status == "complete"' ${exportReport} >/dev/null
              ${
                if verified job then
                  ''
                    # Exit 3 can leave a snapshot. Only promote this successful invocation.
                    set -o pipefail
                    pending="fleet-incomplete,run-''${INVOCATION_ID:?}"
                    id=$(${resticCommand} snapshots --json --tag "$pending" | ${lib.getExe pkgs.jq} -er 'select(length == 1) | .[0].id')
                    ${resticCommand} dump "$id" ${exportReport} | ${pkgs.diffutils}/bin/cmp - ${exportReport}
                    ${lib.optionalString (exports ? services) ''
                      ${resticCommand} ls --json --recursive "$id" \
                        ${serviceHome} "$RUNTIME_DIRECTORY" \
                        | ${lib.getExe pkgs.python3} -P ${../scripts/backup}/backup_tree.py ${serviceHome} --verify
                    ''}
                    ${resticCommand} tag --json --remove "$pending" --add fleet-complete "$id" \
                      | ${lib.getExe pkgs.jq} -es 'last | select(.changed_snapshots == 1)' >/dev/null
                  ''
                else
                  lib.optionalString (config.modules.backup.retentionArgs != [ ]) ''
                    ${resticCommand} forget --prune ${lib.concatStringsSep " " config.modules.backup.retentionArgs}
                  ''
              }
            '';
            serviceConfig = {
              StateDirectory = [ "backup-exports" ];
              StateDirectoryMode = "0700";
              RuntimeDirectoryMode = "0700";
            };
          };
      in
      {
        # `key` in schemaModule deduplicates against the fleet-wide
        # den.aspects.backup._.schema include in defaults.
        imports = [ schemaModule ];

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
        config.systemd.services = lib.listToAttrs (
          map (job: lib.nameValuePair "restic-backups-${job}" (hooks job)) jobs
        );
        config.services.restic.backups = lib.genAttrs jobs (job: {
          paths = lib.mkAfter [ (report job) ];
          extraBackupArgs = lib.optional (verified job) "--tag=fleet-incomplete,run-\${INVOCATION_ID}";
        });
      };

    provides.services.nixos =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      {
        modules.backup.exports.services = [
          (lib.getExe pkgs.python3)
          "-P"
          "${../scripts/backup}/backup_tree.py"
          "${config.users.users.repparw.home}/services"
        ]
        ++ config.modules.backup.requiredServiceDatabases;

        services.restic.backups = lib.genAttrs jobs (job: {
          extraBackupArgs = [
            "--files-from-verbatim=/run/restic-backups-${job}/services.include"
            "--exclude-file=/run/restic-backups-${job}/services.exclude"
          ];
        });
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
          hasHomeBackup = bcfg.liveHome && (options ? home-manager) && (config.home-manager.users ? repparw);
          home = config.users.users.repparw.home;
          homeBackup = config.home-manager.users.repparw.home.backup;
          liveHomeFilesFrom =
            verified:
            let
              raw = lib.concatMap (db: [
                db
                "${db}-wal"
                "${db}-journal"
              ]) homeBackup.sqlite;
            in
            import ../_home-backup.nix {
              inherit lib pkgs home;
              inherit (homeBackup) requiredDirectories;
              sqlite = lib.optionals verified homeBackup.sqlite;
              paths = homeBackup.paths ++ lib.optionals (!verified) raw;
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
            }:
            {
              inherit repository;
              passwordFile = config.sops.secrets.resticPassword.path;
              rcloneConfigFile = config.sops.templates."rclone.conf".path;
              initialize = !verified;
              inhibitsSleep = true;
              paths = bcfg.paths;
              dynamicFilesFrom = lib.mkIf hasHomeBackup (liveHomeFilesFrom verified);
              exclude = directoryExcludes ++ bcfg.excludes;
              extraBackupArgs = [
                "--one-file-system"
              ];
              extraOptions = [
                "rclone.program=${lib.getExe pkgs.rclone}"
                "rclone.connections=2"
              ];
              checkOpts = [ "--read-data-subset=5%" ];
              timerConfig = {
                OnCalendar = onCalendar;
                RandomizedDelaySec = "15min";
                Persistent = true;
              };
            };
        in
        {
          assertions = [
            {
              assertion = bcfg.verifiedDrive -> bcfg.liveHome && bcfg.exports ? services;
              message = "Verified Drive capture requires a live home and staged service databases.";
            }
          ];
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
            excludes =
              map (path: "/var/lib/nixos-containers/*/${path}") [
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
              repository = "rclone:gd-crypt:restic/${config.networking.hostName}";
              verified = bcfg.verifiedDrive;
              onCalendar = "*-*-* 01:00:00";
            };
            claro = mkResticBackup {
              repository = "rclone:claro:restic/${config.networking.hostName}";
              onCalendar = "*-*-* 05:00:00";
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
            RESTIC_EXCLUDES = pkgs.writeText "service-excludes" (pkgs.lib.concatLines directoryExcludes);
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
