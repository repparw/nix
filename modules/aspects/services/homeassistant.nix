{
  ...
}:
{
  den.aspects.nixos-services.provides.homeassistant =
    { ... }:
    {
      service-registry = {
        name = "homeassistant";
        definition = {
          hostname = "home";
          container = true;
          port = 8123;
          auth = "bypass";
          monitor = true;
        };
      };

      nixos =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        let
          cfg = config.modules.services;
          servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
          hassPort = 8123;
        in
        {
          modules.backup.requiredServiceDatabases = [ "hass/home-assistant_v2.db" ];
          networking.firewall.interfaces.eth0.allowedTCPPorts = [ hassPort ];

          containers.homeassistant = servicesLib.mkContainer {
            inherit cfg;
            extraOptions.localAddress = "${cfg.bridgePrefix}.2";
            extraOptions.macvlans = [ "eth0" ];
            forwardPorts = [
              {
                containerPort = hassPort;
                hostPort = hassPort;
                protocol = "tcp";
              }
            ];
            bindMounts."/var/lib/hass" = {
              hostPath = "/home/repparw/services/hass";
              isReadOnly = false;
            };
            extraConfig =
              { pkgs, ... }:
              {
                networking = {
                  useNetworkd = true;
                  firewall.interfaces.eth0.allowedTCPPorts = [ hassPort ];

                  # networkd owns eth0 and would drop the init-added route.
                  interfaces.eth0.ipv4.routes = [
                    {
                      address = "0.0.0.0";
                      prefixLength = 0;
                      via = config.containers.homeassistant.hostAddress;
                      options.onlink = true;
                    }
                  ];
                };

                # Secondary LAN macvlan for L2 ARP presence (nmap_tracker) and
                # local discovery. Keep default route and DNS on eth0 so
                # reverse-proxy and internet traffic stay on the private veth.
                systemd.network = {
                  enable = true;
                  networks."40-mv-eth0" = {
                    matchConfig.Name = "mv-eth0";
                    linkConfig = {
                      MACAddress = "02:68:61:73:73:01";
                      RequiredForOnline = false;
                    };
                    networkConfig = {
                      DHCP = "ipv4";
                      IPv6AcceptRA = false;
                      LinkLocalAddressing = "no";
                    };
                    dhcpV4Config = {
                      ClientIdentifier = "mac";
                      UseDNS = false;
                      UseRoutes = false;
                      UseGateway = false;
                      UseNTP = false;
                    };
                  };
                };

                # The nspawn unit PATH omits system packages, so ssh and nmap
                # must be added explicitly. NMAP_PRIVILEGED tells nmap to use
                # the CAP_NET_RAW/CAP_NET_ADMIN ambient capabilities that the
                # nixpkgs home-assistant module grants for nmap_tracker.
                systemd.services.home-assistant = {
                  path = [
                    pkgs.openssh
                    pkgs.nmap
                  ];
                  environment.NMAP_PRIVILEGED = "1";
                };

                services.home-assistant = {
                  enable = true;
                  configDir = "/var/lib/hass";
                  extraComponents = [
                    "default_config"
                    "wake_on_lan"
                    "google_assistant"
                    "met"
                    "nmap_tracker"
                    "radio_browser"
                    "google_translate"
                    "tuya"
                    "webostv"
                    "wled"
                    "workday"
                    "google_drive"
                  ];
                  # Keep third-party Marketplace-managed components (auth_oidc,
                  # adaptive_lighting) in live /var/lib/hass/custom_components
                  # state instead of Nix symlinks: Marketplace replaces symlinks
                  # with real directories on update, which makes nixpkgs'
                  # preStart `ln -fns` fail on the next restart. Their Python
                  # runtime dependencies still live in extraPackages because
                  # NixOS wraps hass with --skip-pip.
                  extraPackages =
                    ps: with ps; [
                      aiogithubapi # hacs
                      aiofiles
                      jinja2
                      joserfc # auth_oidc
                      anthropic
                      litellm
                      pyyaml # ai_automation_suggester
                      pkgs.openssh
                    ];
                };
              };
          };
        };
    };
}
