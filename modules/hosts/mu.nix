{ den, ... }:
{
  den.aspects.mu = {
    includes = [
      den.aspects.locations._.oci-micro
    ];

    nixos =
      { pkgs, ... }:
      {
        services.tailscale = {
          useRoutingFeatures = "server";
          extraSetFlags = [ "--advertise-exit-node" ];
        };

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
      };
  };
}
