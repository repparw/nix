_: {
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
      { config, lib, ... }:
      let
        cfg = config.modules.services;
        firewall = config.networking.firewall;
        fixedPorts = rules: rules.allowedTCPPorts ++ rules.allowedUDPPorts;
        servicePorts =
          service: lib.optional (service.containerOctet == null && service.port != null) service.port;
        localServices = lib.filterAttrs (_: service: service.host == cfg.hostName) cfg.definitions;
        ports =
          fixedPorts firewall
          ++ lib.concatMap fixedPorts (lib.attrValues firewall.interfaces)
          ++ lib.concatMap servicePorts (lib.attrValues localServices)
          ++ lib.concatMap (c: map (p: p.hostPort) c.forwardPorts) (lib.attrValues config.containers)
          ++ lib.optionals config.services.openssh.enable config.services.openssh.ports
          ++ lib.optional config.services.tailscale.enable config.services.tailscale.port;
      in
      {
        boot.kernel.sysctl."net.ipv4.ip_local_reserved_ports" = lib.concatMapStringsSep "," toString (
          lib.sort builtins.lessThan (lib.unique (builtins.filter (p: p > 0) ports))
        );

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
                path = "/etc/ssh/ssh_host_mldsa44_ed25519_key";
                type = "mldsa44-ed25519";
              }
            ];
          };
          tailscale = {
            enable = true;
            disableTaildrop = true;
            extraSetFlags = [
              "--accept-dns=true"
              "--accept-routes=false"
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
          nameservers = lib.mkMerge [
            (lib.mkBefore [
              "9.9.9.9#dns.quad9.net"
              "149.112.112.112#dns.quad9.net"
            ])
            (lib.mkAfter [ "1.1.1.2#security.cloudflare-dns.com" ])
          ];
        };

        services.resolved = {
          enable = true;
          settings.Resolve = {
            FallbackDNS = "";
            StaleRetentionSec = "15min";
          };
        };
      };
  };

  den.aspects.server.nixos =
    { config, lib, ... }:
    let
      gateway = "${config.modules.services.bridgePrefix}.1";
      hasBridgeContainers = lib.any (c: c.hostAddress == gateway) (lib.attrValues config.containers);
    in
    {
      networking.firewall.extraInputRules = lib.mkIf hasBridgeContainers ''
        iifname "ve-*" ip daddr ${gateway} meta l4proto { tcp, udp } th dport 53 accept comment "container DNS"
      '';
    };
}
