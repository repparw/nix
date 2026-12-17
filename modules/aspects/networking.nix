_:
let
  moshPorts = {
    alpha = 60000;
    pi = 60001;
    epsilon = 60002;
  };
in
{
  den.aspects.networking = {
    provides.mosh-aliases.homeManager =
      { pkgs, lib, ... }:
      let
        moshAlias = name: "${lib.getExe' pkgs.mosh "mosh"} --port=${toString moshPorts.${name}} ${name}";
      in
      {
        home.shellAliases = {
          rpi = moshAlias "pi";
          pc = moshAlias "alpha";
          eps = moshAlias "epsilon";
        };
      };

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
        moshPort = moshPorts.${cfg.hostName} or null;
        firewall = config.networking.firewall;
        fixedPorts = rules: rules.allowedTCPPorts ++ rules.allowedUDPPorts;
        servicePorts =
          service:
          lib.optional (!service.container && service.port != null) service.port
          ++ lib.optional (service.publishedPort != null) service.publishedPort;
        localServices = lib.filterAttrs (_: service: service.host == cfg.hostName) cfg.definitions;
        ports =
          cfg.extraReservedPorts
          ++ fixedPorts firewall
          ++ lib.concatMap fixedPorts (lib.attrValues firewall.interfaces)
          ++ lib.concatMap servicePorts (lib.attrValues localServices)
          ++ lib.concatMap (c: map (p: p.hostPort) c.forwardPorts) (lib.attrValues config.containers)
          ++ lib.optionals config.services.openssh.enable config.services.openssh.ports
          ++ lib.optional config.services.tailscale.enable config.services.tailscale.port
          ++ lib.optional (config.programs.mosh.enable && moshPort != null) moshPort;
      in
      {
        # Keep outgoing connections from claiming a listener's port during a restart.
        # Linux ignores reservations outside the current ephemeral range.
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
