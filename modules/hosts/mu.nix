{ den, lib, ... }:
{
  den.aspects.mu = {
    includes = [
      den.aspects.locations._.oci
      den.aspects.server
      den.aspects.low-memory
    ];

    nixos =
      { pkgs, ... }:
      {
        nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";

        services.tailscale = {
          useRoutingFeatures = "server";
          extraSetFlags = [ "--advertise-exit-node" ];
        };

        # Restrictive second forward hook: tailscaled's ts-forward accepts and
        # marks all traffic from tailscale0 (and ts-postrouting masquerades it),
        # so this chain is what blocks forwarded private/metadata destinations.
        # No masquerade here on purpose: it would duplicate ts-postrouting.
        networking.nftables.tables.tailscale-exit = {
          family = "inet";
          content = ''
            chain forward {
              type filter hook forward priority filter; policy drop;
              iifname "eth0" oifname "tailscale0" ct state established,related accept
              iifname "tailscale0" oifname "eth0" jump internet
            }

            chain internet {
              ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } drop
              ip saddr 100.64.0.0/10 accept
              ip6 saddr fd7a:115c:a1e0::/48 ip6 daddr 2000::/3 accept
            }
          '';
        };

        systemd.services.tailscale-udp-gro = {
          wantedBy = [ "sys-subsystem-net-devices-eth0.device" ];
          after = [ "sys-subsystem-net-devices-eth0.device" ];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "-${pkgs.ethtool}/bin/ethtool -K eth0 rx-udp-gro-forwarding on rx-gro-list off";
          };
        };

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
}
