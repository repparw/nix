{ den, ... }:
{
  den.aspects.nixos-services.provides.market-desk = {
    service-registry = {
      name = "market-desk";
      definition = {
        hostname = "market";
        port = 18129;
        auth = "two_factor";
        monitor = true;
        monitorThroughIngress = true;
      };
    };

    nixos =
      { config, pkgs, ... }:
      let
        port = toString config.modules.services.definitions.market-desk.port;
        # Staged from private repparw/market-desk via scripts/stage-release.sh.
        release = "/persist/market-desk/releases/71a89eb8bbbb54bd8a4ca17bd8c413223e34d184";
        state = "/var/lib/market-desk";
      in
      {
        users.users.market-desk = {
          isSystemUser = true;
          group = "market-desk";
        };
        users.groups.market-desk = { };

        environment.persistence."/persist".directories = [
          {
            directory = state;
            user = "market-desk";
            group = "market-desk";
            mode = "0700";
          }
        ];

        systemd.tmpfiles.rules = [
          "d ${state}/market 0700 market-desk market-desk -"
          "d ${state}/market/thesis 0700 market-desk market-desk -"
        ];
        modules.backup.paths = [ "${state}/market/thesis" ];

        systemd.services.market-desk = {
          description = "Market Desk";
          wantedBy = [ "multi-user.target" ];
          unitConfig.RequiresMountsFor = [
            release
            state
          ];
          environment = {
            HOSTNAME = "127.0.0.1";
            PORT = port;
            NODE_ENV = "production";
            MARKET_CACHE_DIR = "${state}/market";
            CEDEAR_CACHE_DIR = "${state}/cedear";
            MARKET_DATA_MODE = "cache";
            MARKET_CACHE_SOURCE = "synthetic";
            NEXT_TELEMETRY_DISABLED = "1";
          };
          serviceConfig = {
            User = "market-desk";
            Group = "market-desk";
            BindReadOnlyPaths = [ "${release}:/run/market-desk-release" ];
            WorkingDirectory = "/run/market-desk-release";
            ExecStart = "${pkgs.nodejs_24}/bin/node /run/market-desk-release/server.js";
            Restart = "on-failure";
            RestartSec = "10s";
            UMask = "0077";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            PrivateDevices = true;
            ReadWritePaths = [ state ];
            IPAddressDeny = "any";
            IPAddressAllow = "localhost";
          };
        };
      };
  };
}
