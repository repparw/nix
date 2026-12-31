{ den, lib, ... }:
{
  den.aspects.locations = {
    provides.home =
      { host, ... }:
      {
        nixos = {
          services.resolved.settings.Resolve.DNSOverTLS = true;
          networking.nameservers = [
            "2620:fe::fe#dns.quad9.net"
            "2620:fe::9#dns.quad9.net"
            "2606:4700:4700::1112#security.cloudflare-dns.com"
          ];

          systemd.network.networks."10-eth" = {
            matchConfig.Name = "eth0";
            address = [ "${host.lanAddress}/24" ];
            routes = [ { Gateway = "192.168.0.1"; } ];
            networkConfig = {
              DHCP = "no";
              IPv6AcceptRA = true;
              IPv6PrivacyExtensions = false;
            };
            ipv6AcceptRAConfig = {
              UseDNS = false;
              DHCPv6Client = false;
            };
          };

          networking.nftables.tables.lan-server-ipv6 = {
            family = "ip6";
            content = ''
              chain input {
                type filter hook input priority filter - 1; policy accept;
                iifname "eth0" ip6 daddr 2000::/3 meta l4proto { tcp, udp } ct state { new, untracked } counter drop comment "keep LAN services off global IPv6"
              }
            '';
          };
        };
      };

    provides.oci.nixos = {
      nix.settings = {
        max-jobs = lib.mkDefault 1;
        cores = lib.mkDefault 1;
      };

      # The removable GRUB entry needs no NVRAM writes, which OCI VMs
      # do not persist across stop/start.
      boot.loader = {
        efi.efiSysMountPoint = lib.mkDefault "/boot/efi";
        grub = {
          enable = lib.mkDefault true;
          efiSupport = lib.mkDefault true;
          efiInstallAsRemovable = lib.mkDefault true;
          device = lib.mkDefault "nodev";
        };
      };

      boot.initrd.availableKernelModules = [
        "virtio_scsi"
        "virtio_pci"
        "virtio_blk"
      ];

      systemd.network.networks."10-eth" = {
        matchConfig.Name = "eth0";
        networkConfig = {
          DHCP = "yes";
          IPv6AcceptRA = true;
          IPv6PrivacyExtensions = false;
        };
        dhcpV4Config.UseDNS = false;
        dhcpV6Config.UseDNS = false;
        ipv6AcceptRAConfig.UseDNS = false;
      };
    };

    provides.oci-micro = {
      includes = [
        den.aspects.locations._.oci
        den.aspects.server
        den.aspects.low-memory
      ];

      nixos = {
        nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";

        fileSystems = {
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
    };
  };
}
