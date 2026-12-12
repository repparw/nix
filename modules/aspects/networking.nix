{ den, ... }: {
  den.aspects.networking = {
    provides.wireless.nixos =
      { lib, ... }:
      {
        networking.wireless.iwd = {
          enable = true;
          settings = {
            General.AddressRandomization = "network";
            Settings.AutoConnect = true;
          };
        };
        systemd.services.iwd.wantedBy = lib.mkForce [ ];
      };

    nixos =
      { lib, ... }:
      {
        programs.ssh.knownHosts = lib.concatMapAttrs (
          name: host:
          let
            hostNames = [
              name
              host.serviceAddress
            ]
            ++ lib.optional (host ? lanAddress) host.lanAddress;
          in
          lib.genAttrs' [ "p384" "hybrid" ] (
            kind:
            lib.nameValuePair "fleet-${name}-${kind}" {
              inherit hostNames;
              publicKeyFile = ./ssh-hosts/${name}-${kind}.pub;
            }
          )
        ) (lib.concatMapAttrs (_: hosts: hosts) den.hosts);

        programs.mosh = {
          enable = true;
          openFirewall = false;
        };

        services = {
          fail2ban.enable = true;
          openssh = {
            enable = true;
            openFirewall = false;
            settings.PasswordAuthentication = false;
            hostKeys = [
              {
                path = "/etc/ssh/ssh_host_ecdsa_p384_key";
                type = "ecdsa";
                bits = 384;
              }
              {
                path = "/etc/ssh/ssh_host_ed25519_key";
                type = "ed25519";
              }
              {
                path = "/etc/ssh/ssh_host_mldsa44_ed25519_key";
                type = "mldsa44-ed25519";
              }
              {
                bits = 4096;
                path = "/etc/ssh/ssh_host_rsa_key";
                type = "rsa";
              }
            ];
          };
          tailscale = {
            enable = true;
            disableTaildrop = true;
            extraSetFlags = [
              "--accept-dns=true"
              "--accept-routes=false"
              "--netfilter-mode=off"
            ];
          };
        };

        systemd.network = {
          enable = true;
          wait-online.enable = false;
        };

        networking = {
          useNetworkd = true;
          useDHCP = false;
          nftables.enable = true;
          usePredictableInterfaceNames = false;
          firewall.checkReversePath = false;
          firewall.trustedInterfaces = [ "tailscale0" ];
          nameservers = [
            "1.1.1.1#cloudflare-dns.com"
            "1.0.0.1#cloudflare-dns.com"
            "9.9.9.9#dns.quad9.net"
          ];
        };

        # Strict DoT stalled queries 5s per server when the idle 853 session
        # silently died across NAT/idle drops (#325: headless hosts now use
        # plain DNS, alpha keeps DoT). TimeoutSec bounds each attempt so a
        # dead session costs ~2s per server instead of 5s — with three
        # upstreams the worst case is ~6s, inside the glance monitor's 10s
        # check timeout and near the fleet-health probe's 6s budget.
        services.resolved = {
          enable = true;
          settings.Resolve = {
            DNSOverTLS = lib.mkDefault false;
            TimeoutSec = "2s";
            StaleRetentionSec = "15min";
          };
        };
      };
  };
}
