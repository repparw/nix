{ den, lib, ... }:
{
  den.aspects.nixos-services.provides.reddit-proxy = {
    service-registry = [
      {
        name = "reddit-proxy";
        definition = {
          port = 3128;
        };
      }
    ];

    nixos =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      {
        options.modules.reddit-proxy.enable = lib.mkEnableOption "Reddit CONNECT proxy for Epsilon Glance (Pi only)";

        config = lib.mkIf config.modules.reddit-proxy.enable {
          services.tinyproxy = {
            enable = true;
            settings = {
              Listen = config.modules.services.hostAddresses.pi;
              Port = 3128;
              Allow = [ config.modules.services.hostAddresses.epsilon ];
              ConnectPort = [ 443 ];
              Filter = pkgs.writeText "tinyproxy-reddit-filter" "^\\(www\\|oauth\\)\\.reddit\\.com$\n";
              FilterDefaultDeny = "Yes";
              FilterURLs = "Off";
            };
          };

          systemd.services.tinyproxy = {
            after = [ "tailscaled.service" ];
            serviceConfig.RestartSec = "10s";
          };
        };
      };
  };
}
