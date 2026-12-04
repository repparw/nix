{
  den,
  inputs ? null,
  lib ? null,
  ...
}:
{
  den.aspects.backup = {
    includes = [ den.aspects.backup._.restic ];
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
              exec python3 ${../scripts/prepare-backup-exports.py} ${pkgs.writeText "backup-exports.json" (builtins.toJSON exports)} ${mkExportReport name}
            '';
          };
        mkBackupHooks =
          name:
          let
            exportReport = mkExportReport name;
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
            pruneUploadArgs = lib.filter (lib.hasPrefix "--limit-upload=") backup.extraBackupArgs;
            pruneCommand =
              resticCommand
              + lib.optionalString (pruneUploadArgs != [ ]) " ${lib.escapeShellArgs pruneUploadArgs}";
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
                ${pruneCommand} forget --prune ${lib.concatStringsSep " " config.modules.backup.retentionArgs}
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
          exports = lib.mkOption {
            description = "Native exports prepared or checked for freshness before the scheduled or manual offsite backup.";
            default = { };
            type = lib.types.attrsOf (
              lib.types.submodule {
                options = {
                  unit = lib.mkOption {
                    type = lib.types.nullOr lib.types.str;
                    default = null;
                    description = "Export unit to run, or null to check artifacts produced by the app scheduler.";
                  };
                  machine = lib.mkOption {
                    type = lib.types.nullOr lib.types.str;
                    default = null;
                    description = "Nspawn machine containing the export unit, or null for a host unit.";
                  };
                  path = lib.mkOption { type = lib.types.str; };
                  pattern = lib.mkOption { type = lib.types.str; };
                  statusFile = lib.mkOption {
                    type = lib.types.nullOr lib.types.str;
                    default = null;
                    description = "Optional producer quality report; degraded exports must not count as complete.";
                  };
                  maxAgeSeconds = lib.mkOption {
                    type = lib.types.ints.positive;
                    default = 3600;
                    description = "Maximum artifact age. When unit is set, at least one artifact must also be new or refreshed.";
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
          homeState = lib.mkOption {
            description = ''
              Curated home-relative paths backed up directly by Restic.
              Selected SQLite files are snapshotted separately.
            '';
            type = lib.types.listOf lib.types.str;
            default = [ ];
          };
          homeStateExcludes = lib.mkOption {
            description = "Home-relative directories omitted from the direct backup file list.";
            type = lib.types.listOf lib.types.str;
            default = [ ];
          };
          homeStateCritical = lib.mkOption {
            description = ''
              Subset of homeState guarded as critical without staging copies:
              when a source exists it must be unlocked and parseable, and once
              recorded under persistentStateDir/.critical-seen a missing source
              fails the export so it cannot silently drop out of coverage.
            '';
            type = lib.types.listOf lib.types.str;
            default = [ ];
          };
          homeStateExportScript = lib.mkOption {
            description = "Exporter for SQLite snapshots and the direct Restic file list.";
            type = lib.types.nullOr lib.types.package;
            default = null;
          };
        };
        config.systemd.services.restic-backups-offsite = mkBackupHooks "offsite";
        config.systemd.services.restic-backups-claro = lib.mkIf (config.services.restic.backups ? claro) (
          mkBackupHooks "claro"
        );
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
  perSystem = { pkgs, ... }: {
    checks.backup-exports =
      let
        piPostStart = builtins.unsafeDiscardStringContext (
          inputs.self.nixosConfigurations.pi.config.systemd.services.restic-backups-offsite.postStart
        );
        lines = lib.splitString "\n" piPostStart;
        pruneLine = lib.findFirst (lib.hasInfix "forget --prune") "" lines;
        unlockLine = lib.findFirst (lib.hasInfix " unlock") "" lines;
      in
      assert lib.hasInfix "rclone.connections=2" pruneLine;
      assert lib.hasInfix "rclone.connections=2" unlockLine;
      assert lib.hasInfix "--limit-upload=2048" pruneLine;
      assert lib.elem "rclone.connections=2"
        inputs.self.nixosConfigurations.pi.config.services.restic.backups.claro.extraOptions;
      pkgs.runCommand "backup-exports" { nativeBuildInputs = [ pkgs.python3 ]; } ''
        PYTHONDONTWRITEBYTECODE=1 python3 ${../_tests/backup-exports.py} ${../scripts/prepare-backup-exports.py}
        PYTHONDONTWRITEBYTECODE=1 python3 ${../_tests/wealthfolio-backup.py} ${../scripts/wealthfolio-backup.py}
        touch "$out"
      '';
  };

}
