{ den, ... }:
{
  den.aspects.server-backup = {
    includes = [ den.aspects.host-backup ];
    nixos =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        home = config.users.users.repparw.home;
        selection = config.home-manager.users.repparw.home.backup;
        dynamicFilesFrom = import ../_home-backup.nix {
          inherit lib pkgs home;
          required = [
            "${home}/.ssh"
            "${home}/services"
          ];
          optional = selection.paths ++ [
            "Documents"
            "Pictures"
          ];
        };
      in
      {
        modules.backup.paths = [ "/home/containers/config" ];
        modules.backup.excludes = map (suffix: "${home}/${suffix}") selection.excludes;
        services.restic.backups = lib.genAttrs [ "offsite" "claro" ] (_: {
          inherit dynamicFilesFrom;
        });
      };
  };

  den.aspects.host-backup = {
    includes = [ den.aspects.backup ];
    nixos =
      { config, lib, ... }:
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
          ];
        };
        services.restic.backups.offsite.extraBackupArgs = [
          "--one-file-system"
        ];
        systemd.tmpfiles.rules = [ "d /var/lib/host-recovery 0700 root root -" ];
      };
  };
}
