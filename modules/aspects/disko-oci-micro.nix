{
  inputs,
  ...
}:
{
  # Disko layout for the OCI micro hosts (iota, mu). Their disks are clones
  # with identical filesystem UUIDs and partition sizes (see
  # `locations._.oci-micro`); the only per-host difference is the disk serial
  # in the by-id path below.
  den.aspects.disko-oci-micro = {
    nixos =
      {
        config,
        lib,
        ...
      }:
      {
        imports = [ inputs.disko.nixosModules.disko ];

        disko = {
          enableConfig = true;
          devices.disk.main = {
            type = "disk";
            device =
              {
                iota = "/dev/disk/by-id/scsi-3606c15a3512a446493c2fb27bc252889";
                mu = "/dev/disk/by-id/scsi-3601833459dc94fd2b6a8507833a67f23";
              }
              .${config.networking.hostName}
                or (throw "disko-oci-micro: unsupported host ${config.networking.hostName}");
            content = {
              type = "gpt";
              partitions = {
                ESP = {
                  # Live ESP is 106M.
                  size = "106M";
                  type = "EF00";
                  content = {
                    type = "filesystem";
                    format = "vfat";
                    # Live vfat label.
                    extraArgs = [
                      "-n"
                      "UEFI"
                    ];
                    mountpoint = "/boot/efi";
                  };
                };
                boot = {
                  # Live boot partition is 1023M.
                  size = "1023M";
                  content = {
                    type = "filesystem";
                    format = "ext4";
                    # Live ext4 label.
                    extraArgs = [
                      "-L"
                      "BOOT"
                    ];
                    mountpoint = "/boot";
                  };
                };
                root = {
                  size = "100%";
                  content = {
                    type = "filesystem";
                    format = "ext4";
                    # Live ext4 label.
                    extraArgs = [
                      "-L"
                      "cloudimg-rootfs"
                    ];
                    mountpoint = "/";
                    # The only live root option; NixOS auto-adds it again for
                    # this needed-for-boot mount, so the pin below forces the
                    # single-element list.
                    mountOptions = [ "x-initrd.mount" ];
                  };
                };
              };
            };
          };
        };

        # The live OCI disks also have an unformatted 4M partition (sda14)
        # that NixOS never references; it is intentionally not modelled.
        # No swap is declared here either: `low-memory` owns the swapfile.
        #
        # Live-compatibility pins over Disko's generated config. Disko's
        # by-partlabel devices do not match the live disks (only the root
        # partition has a PARTLABEL), so pin the live by-uuid devices. The
        # root option pin preserves the exact pre-Disko list; `mkForce` also
        # overrides NixOS's automatic duplicate `x-initrd.mount`. Remove the
        # pins only together with a relabel or reinstall that adopts Disko's
        # devices.
        fileSystems = {
          "/" = {
            device = lib.mkForce "/dev/disk/by-uuid/61d93295-69b3-4851-b245-53f83b6f58a0";
            options = lib.mkForce [ "x-initrd.mount" ];
          };

          "/boot" = {
            device = lib.mkForce "/dev/disk/by-uuid/fb773a80-18eb-4cc4-bf2d-1f222bf8a207";
          };

          "/boot/efi" = {
            device = lib.mkForce "/dev/disk/by-uuid/580C-A9D7";
          };
        };
      };
  };
}
