{ den, ... }:
{
  den.aspects.nixos-services.provides.wealthfolio = {
    service-registry = {
      name = "wealthfolio";
      definition = {
        hostname = "finance";
        port = 18089;
        auth = "two_factor";
        monitor = true;
      };
    };

    nixos =
      { config, lib, pkgs, ... }:
      let
        cfg = config.modules.services;
        service = cfg.definitions.wealthfolio;
        edgeAddress = cfg.hostAddresses.${cfg.publicEdgeHost};
        localPort = 18088;
        keyFile = config.sops.secrets.wealthfolioKey.path;
        backupDir = "/var/lib/wealthfolio-backup/current";
      in
      {
        sops.secrets.wealthfolioKey = {
          sopsFile = ../../../secrets/wealthfolio-alpha.sops.yaml;
          owner = "root";
          mode = "0400";
          restartUnits = [ "wealthfolio.service" ];
        };

        services.wealthfolio = {
          enable = true;
          address = "127.0.0.1";
          port = localPort;
          openFirewall = false;
          secretKeyFile = keyFile;
          authRequired = false;
          corsAllowOrigins = "https://${service.hostname}.${cfg.domain}";
          cookieSecure = "true";
        };

        # The upstream server refuses unauthenticated non-loopback listeners.
        # The separate socket is reachable only from the authenticated edge.
        systemd.services.wealthfolio.environment = {
          TZ = "UTC";
          WF_MCP_ENABLED = "true";
        };
        systemd.sockets.wealthfolio-edge = {
          wantedBy = [ "sockets.target" ];
          socketConfig = {
            ListenStream = "${cfg.hostAddresses.${cfg.hostName}}:${toString service.port}";
            FreeBind = true;
          };
        };
        systemd.services.wealthfolio-edge = {
          requires = [ "wealthfolio.service" ];
          after = [ "wealthfolio.service" ];
          serviceConfig = {
            ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString localPort}";
            DynamicUser = true;
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
          };
        };

        # tailscale0 is otherwise trusted by the host firewall. Use a separate
        # base chain so an accept in another input chain cannot bypass this.
        networking.nftables.tables.wealthfolio-edge = {
          family = "inet";
          content = ''
            chain input {
              type filter hook input priority filter - 5; policy accept;
              iifname "tailscale0" ip saddr ${edgeAddress} ip daddr ${cfg.hostAddresses.${cfg.hostName}} tcp dport ${toString service.port} accept
              tcp dport ${toString service.port} counter drop
            }
          '';
        };

        # Copy a quiescent database generation, including the profile
        # registry and encryption key. Publish one archive under the same
        # lock used by Alpha's Restic wrapper so readers see a stable export.
        modules.backup = {
          paths = [ backupDir ];
          exports.wealthfolio = {
            unit = "wealthfolio-backup.service";
            path = backupDir;
            pattern = "wealthfolio.tar";
          };
        };

        systemd.services.wealthfolio-backup = {
          description = "Create consistent Wealthfolio backup";
          path = with pkgs; [
            coreutils
            gnutar
            systemd
            util-linux
          ];
          unitConfig.RequiresMountsFor = "/run/home-state-backup";
          serviceConfig = {
            Type = "oneshot";
            StateDirectory = "wealthfolio-backup";
            StateDirectoryMode = "0700";
            UMask = "0077";
            TimeoutStartSec = "infinity";
          };
          script = ''
            set -euo pipefail
            systemctl is-active --quiet wealthfolio.service
            stage=$(mktemp -d /var/lib/wealthfolio-backup/stage.XXXXXXXX)
            restore_service=1
            cleanup() {
              if [ "$restore_service" = 1 ]; then
                systemctl start wealthfolio.service wealthfolio-edge.socket || true
              fi
              rm -rf -- "$stage"
            }
            trap cleanup EXIT

            systemctl stop wealthfolio-edge.socket wealthfolio-edge.service
            systemctl stop wealthfolio.service
            mkdir -m 0700 "$stage/data"
            cp -a /var/lib/wealthfolio/. "$stage/data/"
            install -m 0400 ${lib.escapeShellArg keyFile} "$stage/secret-key"
            systemctl start wealthfolio.service wealthfolio-edge.socket
            restore_service=0

            tar -C "$stage" -cf "$stage/wealthfolio.tar" data secret-key
            test -s "$stage/wealthfolio.tar"
            mkdir -p ${lib.escapeShellArg backupDir}
            exec 9>/run/home-state-backup/.stage.lock
            flock -x 9
            mv -f "$stage/wealthfolio.tar" ${lib.escapeShellArg backupDir}/wealthfolio.tar
          '';
        };
      };
  };
}
