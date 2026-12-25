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

                  interfaces.eth0.ipv4.routes = [
                    {
                      address = "0.0.0.0";
                      prefixLength = 0;
                      via = config.containers.homeassistant.hostAddress;
                      options.onlink = true;
                    }
                  ];
                };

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
                  extraPackages =
                    ps: with ps; [
                      aiogithubapi
                      aiofiles
                      jinja2
                      joserfc
                      anthropic
                      litellm
                      pyyaml
                      pkgs.openssh
                    ];
                };
              };
          };
        };
    };
}
