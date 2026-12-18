{ den, ... }:
{
  den.aspects.backup = {
    includes = [ den.aspects.backup._.restic ];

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
          {
            name,
            reuseFrom ? null,
            maxAge ? null,
          }:
          let
            args = [
              "${../scripts/prepare-backup-exports.py}"
              "${pkgs.writeText "backup-exports.json" (builtins.toJSON exports)}"
              (mkExportReport name)
              "--max-workers"
              (toString config.modules.backup.exportMaxWorkers)
            ]
            ++ lib.optionals (reuseFrom != null && maxAge != null) [
              "--reuse-from"
              reuseFrom
              "--max-age"
              (toString maxAge)
            ];
          in
          pkgs.writeShellApplication {
            name = "prepare-${name}-exports";
            runtimeInputs = [
              pkgs.python3
              pkgs.systemd
            ];
            text = ''
              exec python3 ${lib.escapeShellArgs args}
            '';
          };
        mkBackupHooks =
          {
            name,
            reuseFrom ? null,
            maxAge ? null,
          }:
          let
            exportReport = mkExportReport name;
            prepareExports = mkPrepareExports {
              inherit name reuseFrom maxAge;
            };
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
            preStart = lib.mkMerge [
              (lib.mkIf (exports != { }) (lib.mkBefore "${lib.getExe prepareExports}\n"))
              (lib.mkAfter "${resticCommand} unlock\n")
            ];
            postStart = lib.mkIf (exports != { }) ''
              ${lib.getExe pkgs.python3} ${../scripts/prepare-backup-exports.py} --check ${exportReport}
              ${lib.optionalString (config.modules.backup.retentionArgs != [ ]) ''
                ${resticCommand} unlock
                ${resticCommand} forget --prune ${lib.concatStringsSep " " config.modules.backup.retentionArgs}
              ''}
            '';
            serviceConfig = lib.mkIf (exports != { }) {
              StateDirectory = [ "backup-exports" ];
              StateDirectoryMode = "0700";
            };
          };
      in
      {
        options.modules.backup = {
          retentionArgs = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [
              "--keep-daily 7"
              "--keep-weekly 4"
              "--keep-monthly 12"
            ];
            description = "Restic forget arguments, applied only after a complete export and successful upload.";
          };
          exportMaxWorkers = lib.mkOption {
            type = lib.types.ints.positive;
            default = 4;
            description = "Maximum number of native backup export units to run concurrently.";
          };
          exportReuseMaxAge = lib.mkOption {
            type = lib.types.ints.unsigned;
            default = 21600;
            description = ''
              Maximum age in seconds of a complete offsite export report that
              restic-backups-claro may reuse instead of re-running export units.
              Defaults to 6 hours, covering the 4-hour schedule gap between the
              01:00 offsite backup and the 05:00 claro backup plus timer jitter.
              RPO tradeoff: reusing the 01:00 offsite export generation means
              the 05:00 claro snapshot backs up exported application state from
              01:00 rather than 05:00, while non-exported filesystem paths are
              still read at 05:00.
            '';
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
                    description = "Optional producer quality report; degraded exports must not count as complete.";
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
        config.systemd.services.restic-backups-offsite = mkBackupHooks { name = "offsite"; };
        # Reuse a fresh complete offsite export generation so claro avoids
        # re-running all export units nightly. RPO tradeoff: exported app state
        # in the 05:00 claro snapshot comes from the 01:00 offsite run, while
        # non-exported filesystem paths are still read at 05:00.
        config.systemd.services.restic-backups-claro =
          lib.mkIf (config.services.restic.backups ? claro)
            (mkBackupHooks {
              name = "claro";
              reuseFrom = mkExportReport "offsite";
              maxAge = config.modules.backup.exportReuseMaxAge;
            });
        config.services.restic.backups.offsite.paths = lib.mkIf (exports != { }) (
          lib.mkAfter [ (mkExportReport "offsite") ]
        );
      };

    provides.restic = {
      nixos =
        {
          config,
          pkgs,
          lib,
          ...
        }:
        let
          bcfg = config.modules.backup;
          repository =
            if bcfg.repository != null then
              bcfg.repository
            else
              "rclone:gd-crypt:restic/${config.networking.hostName}";
        in
        {
          sops.secrets = {
            resticPassword = {
              sopsFile = ../../secrets/backup.sops.yaml;
            };
            rcloneDriveId.sopsFile = ../../secrets/rclone.sops.yaml;
            rcloneDriveSecret.sopsFile = ../../secrets/rclone.sops.yaml;
            rcloneDriveToken.sopsFile = ../../secrets/rclone.sops.yaml;
            rcloneCrypt.sopsFile = ../../secrets/rclone.sops.yaml;
            rcloneClarodrive.sopsFile = ../../secrets/rclone.sops.yaml;
            rcloneClarodriveUser.sopsFile = ../../secrets/rclone.sops.yaml;
            rcloneClarodriveUrl.sopsFile = ../../secrets/rclone.sops.yaml;
          };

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

          services.restic.backups.offsite = {
            inherit repository;
            passwordFile = config.sops.secrets.resticPassword.path;
            rcloneConfigFile = config.sops.templates."rclone.conf".path;
            initialize = true;
            inhibitsSleep = true;
            paths = bcfg.paths;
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
            extraOptions = [
              "rclone.program=${lib.getExe pkgs.rclone}"
              "rclone.connections=2"
            ];
            pruneOpts = lib.optionals (bcfg.exports == { }) bcfg.retentionArgs;
            checkOpts = [ "--read-data-subset=5%" ];
            timerConfig = {
              OnCalendar = "*-*-* 01:00:00";
              RandomizedDelaySec = "15min";
              Persistent = true;
            };
          };

          services.restic.backups.claro = {
            inherit (config.services.restic.backups.offsite)
              exclude
              passwordFile
              rcloneConfigFile
              initialize
              inhibitsSleep
              extraOptions
              extraBackupArgs
              checkOpts
              ;
            # Avoid inheriting offsite's report or creating a Claro submodule
            # on hosts where the Claro backup is not configured.
            paths =
              lib.filter (
                path: path != "/var/lib/backup-exports/offsite.json"
              ) config.services.restic.backups.offsite.paths
              ++ lib.optionals (bcfg.exports != { }) [ "/var/lib/backup-exports/claro.json" ];
            repository = "rclone:claro:restic/${config.networking.hostName}";
            pruneOpts = lib.optionals (bcfg.exports == { }) bcfg.retentionArgs;
            timerConfig = {
              OnCalendar = "*-*-* 05:00:00";
              RandomizedDelaySec = "15min";
              Persistent = true;
            };
          };

          systemd.services.restic-size-report = {
            description = "Report offsite restic repository size to Discord";
            after = [ "network-online.target" ];
            wants = [ "network-online.target" ];
            path = [
              pkgs.rclone
              pkgs.restic
              pkgs.jq
              pkgs.curl
              pkgs.gawk
            ];
            environment = {
              RCLONE_CONFIG = config.sops.templates."rclone.conf".path;
              RESTIC_PASSWORD_FILE = config.sops.secrets.resticPassword.path;
            };
            serviceConfig = {
              Type = "oneshot";
              TimeoutStartSec = "30min";
            };
            script =
              let
                discordNotify =
                  (import ../_services/lib.nix { inherit lib pkgs; }).mkDiscordNotify pkgs
                    config.modules.services.discordChannelId;
              in
              ''
                host=$(cat /etc/hostname)
                repo="rclone:gd-crypt:restic/$host"
                rclone_remote="gd-crypt:restic/$host"

                size_json=$(rclone size "$rclone_remote" --json)
                bytes=$(jq -r .bytes <<<"$size_json")
                objects=$(jq -r .count <<<"$size_json")
                gib=$(awk -v b="$bytes" 'BEGIN{printf "%.1f", b/1073741824}')

                snaps=$(RESTIC_REPOSITORY="$repo" ${lib.getExe pkgs.restic} snapshots --json | jq length)

                ${lib.getExe discordNotify} post \
                  "*$host* offsite: ''${gib} GiB across $snaps snapshots ($objects objects)" >/dev/null || true
              '';
          };

          systemd.timers.restic-size-report = {
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnCalendar = "Mon *-*-* 07:00:00";
              Persistent = true;
              RandomizedDelaySec = "10min";
            };
          };
        };
    };
  };
  perSystem =
    { pkgs, ... }:
    {
      checks.backup-exports =
        pkgs.runCommand "backup-exports" { nativeBuildInputs = [ pkgs.python3 ]; }
          ''
            PYTHONDONTWRITEBYTECODE=1 python3 ${../_tests/backup-exports.py} ${../scripts/prepare-backup-exports.py}
            touch "$out"
          '';
    };

}
