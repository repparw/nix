{ den, ... }:
{
  den.aspects.iota = {
    includes = [
      den.aspects.locations._.oci-micro
    ];

    nixos.fileSystems = {
      "/" = {
        device = "/dev/disk/by-uuid/61d93295-69b3-4851-b245-53f83b6f58a0";
        fsType = "ext4";
      };

      "/boot" = {
        device = "/dev/disk/by-uuid/fb773a80-18eb-4cc4-bf2d-1f222bf8a207";
        fsType = "ext4";
      };

      "/boot/efi" = {
        device = "/dev/disk/by-uuid/580C-A9D7";
        fsType = "vfat";
      };
    };
  };
}
