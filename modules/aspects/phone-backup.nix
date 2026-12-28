{ lib, ... }:
let
  phone =
    { config, pkgs, ... }:
    let
      servicesLib = import ../_services/lib.nix { inherit lib pkgs; };
      key = config.modules.phoneBackup.publicKeyFile;
      home = "/home/repparw";
      storage = "${home}/.phone-backup";
      image = "${storage}/s23.ext4";
      mount = "/srv/phone";
      jail = "${mount}/s23";
      inbox = "${jail}/incoming";
      size = toString (1024 * 1024 * 1024);
      provision = pkgs.writeShellApplication {
        name = "phone-backup-provision";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.util-linux
          pkgs.e2fsprogs
        ];
        text = ''
          [[ $EUID -eq 0 ]]
          umask 077
          mountpoint -q ${home}
          # Never recreate or format an existing image, even after a failed run.
          mkdir -m 0700 ${storage}
          cd ${storage}
          mkdir -m 0755 seed seed/s23
          install -d -m 0770 -o root -g phone-backup seed/s23/incoming
          fallocate -l ${size} staging
          mkfs.ext4 -q -m 0 -E nodiscard -d seed staging
          mv staging s23.ext4
          rmdir seed/s23/incoming seed/s23 seed
          chattr +i .
        '';
      };
    in
    {
      options.modules.phoneBackup.publicKeyFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "Root-controlled file containing the dedicated S23 public key. Null disables ingress.";
      };

      config = lib.mkIf (key != null) {
        users.groups.phone-backup = { };
        users.users.phone-backup = {
          isSystemUser = true;
          group = "phone-backup";
          shell = "${pkgs.shadow}/bin/nologin";
          home = "/incoming";
          # StrictModes rejects a direct key path under the group-writable Nix
          # store. NixOS installs this as a root-owned regular file under /etc.
          openssh.authorizedKeys.keyFiles = [ key ];
        };
        services.openssh.extraConfig = ''
          Match User phone-backup
            AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u
            AuthenticationMethods publickey
            ChrootDirectory ${jail}
            ForceCommand internal-sftp -d /incoming -u 0077 -P symlink,hardlink
            DisableForwarding yes
            PermitTunnel no
            PermitTTY no
            PermitUserRC no
          Match all
        '';

        # The image lives on NVMe. Its root-owned parent is locked against
        # rename. The chroot exists only inside the mounted filesystem.
        boot.kernelModules = [ "loop" ];
        environment.systemPackages = [ provision ];
        systemd.services.phone-storage-check = {
          unitConfig.RequiresMountsFor = home;
          unitConfig.ConditionPathExists = image;
          serviceConfig.Type = "oneshot";
          path = [
            pkgs.util-linux
            pkgs.e2fsprogs
          ];
          script = ''
            mountpoint -q ${home}
            test "$(realpath -e ${image})" = ${image}
            test "$(stat -c '%u:%a' ${storage})" = 0:700
            lsattr -d ${storage} | grep -q '^[^ ]*i'
            test -f ${image}
            test "$(stat -c '%u:%a:%s:%h' ${image})" = 0:600:${size}:1
          '';
        };
        systemd.mounts = [
          {
            what = image;
            where = mount;
            type = "ext4";
            options = "loop,nodev,nosuid,noexec,nosymfollow";
            wantedBy = [ "multi-user.target" ];
            # Start after normal boot services, outside the local-fs transaction.
            unitConfig.DefaultDependencies = false;
            before = [ "umount.target" ];
            conflicts = [ "umount.target" ];
            requires = [ "phone-storage-check.service" ];
            after = [ "phone-storage-check.service" ];
            unitConfig.RequiresMountsFor = home;
            unitConfig.ConditionPathExists = image;
          }
        ];

        # Check local storage only. A missing image marks the fleet export
        # incomplete without making other Pi data wait for the phone.
        modules.backup.paths = [ inbox ];
        modules.backup.excludes = [
          "${inbox}/*.partial"
          "${inbox}/**/*.partial"
        ];
        modules.backup.exports.phone = servicesLib.backupUnit null "phone-storage-ready.service";
        systemd.services.phone-storage-ready = {
          # A check during rollback must not start a stopped mount.
          after = [ "srv-phone.mount" ];
          serviceConfig.Type = "oneshot";
          script = ''
            ${pkgs.util-linux}/bin/mountpoint -q ${mount}
            test "$(stat -c '%U:%G:%a' ${inbox})" = root:phone-backup:770
          '';
        };
      };
    };
in
{
  den.aspects.phone-backup.nixos = phone;

  # Keep this opt-in KVM drill out of routine fleet builds.
  perSystem =
    { pkgs, system, ... }:
    lib.optionalAttrs (system == "x86_64-linux") {
      legacyPackages.phone-backup-vm = import ../_tests/phone-backup-vm.nix { inherit pkgs phone; };
    };
}
