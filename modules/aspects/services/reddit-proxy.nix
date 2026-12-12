{ den, lib, ... }:
{
  den.aspects.nixos-services.provides.reddit-proxy = {
    # Internal-only: no hostname, served on Pi's Tailscale address for
    # Epsilon Glance. The registry entry only carries the port fact so
    # modules/_services/glance.nix can build the proxy URLs.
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
      let
        cfg = config.modules.reddit-proxy;
        # Keep in sync with the service-registry entry above.
        port = 3128;
      in
      {
        options.modules.reddit-proxy.enable = lib.mkEnableOption "Reddit CONNECT proxy for Epsilon Glance (Pi only)";

        config = lib.mkIf cfg.enable {
          systemd.services.reddit-proxy = {
            description = "Reddit-only HTTP CONNECT proxy for Epsilon Glance";
            wantedBy = [ "multi-user.target" ];
            after = [ "network-online.target" ];
            wants = [ "network-online.target" ];
            serviceConfig = {
              Type = "simple";
              DynamicUser = true;
              ExecStart =
                "${lib.getExe pkgs.python3} ${./reddit-proxy/reddit_connect_proxy.py}"
                + " --bind ${config.modules.services.hostAddresses.pi} --port ${toString port}";
              Restart = "on-failure";
              RestartSec = "10s";
              NoNewPrivileges = true;
              ProtectSystem = "strict";
              ProtectHome = true;
              PrivateTmp = true;
              PrivateDevices = true;
              CapabilityBoundingSet = "";
              LockPersonality = true;
              RestrictAddressFamilies = [
                "AF_INET"
                "AF_INET6"
                "AF_UNIX"
              ];
              RestrictSUIDSGID = true;
            };
          };
        };
      };
  };
}
