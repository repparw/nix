{ ... }:
{
  den.aspects.nixos-services.provides.wealthfolio = {
    service-registry = {
      name = "wealthfolio";
      definition = {
        hostname = "portfolio";
        port = 18089;
        auth = "two_factor";
        container = true;
        monitor = true;
        healthcheck = "/api/v1/auth/status";
      };
    };

    nixos =
      {
        config,
        lib,
        options,
        pkgs,
        ...
      }:
      let
        cfg = config.modules.services;
        service = cfg.definitions.wealthfolio;
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
        userBase = 458752;
        appUid = 1000;
        owner = toString (userBase + appUid);
        state = "/var/lib/private/wealthfolio";
        oidc = {
          enable = true;
          issuerUrl = config.sops.placeholder.wealthfolioOidcIssuerUrl;
          clientId = config.sops.placeholder.wealthfolioOidcClientId;
          clientSecretFile = "/run/wealthfolio-oidc-secret";
          redirectUrl = "https://${service.hostname}.${cfg.domain}/api/v1/auth/oidc/callback";
          # A signed-in web session can switch between all profiles.
          allowedEmails = [ "ubritos@gmail.com" ];
        };
        keyFile = config.sops.secrets.wealthfolioKey.path;
        backupDir = "/var/lib/wealthfolio-backup/current";
      in
      {
        sops.secrets =
          lib.genAttrs
            [
              "wealthfolioKey"
              "wealthfolioOidcIssuerUrl"
              "wealthfolioOidcClientId"
              "wealthfolioOidcClientSecret"
            ]
            (_: {
              sopsFile = ../../../secrets + "/${config.networking.hostName}/wealthfolio.sops.yaml";
              uid = userBase;
              mode = "0400";
              restartUnits = [ "container@wealthfolio.service" ];
            });

        # Cloudflare assigns these at provisioning. EnvironmentFile overrides
        # the module's placeholders after sops-nix renders the registration.
        sops.templates."wealthfolio-oidc.env" = {
          uid = userBase;
          mode = "0400";
          restartUnits = [ "container@wealthfolio.service" ];
          content = ''
            WF_OIDC_ISSUER_URL=${oidc.issuerUrl}
            WF_OIDC_CLIENT_ID=${oidc.clientId}
          '';
        };

        systemd.tmpfiles.rules = [ "d ${state} 0700 ${owner} ${owner} -" ];

        containers.wealthfolio = servicesLib.mkContainer {
          inherit cfg;
          privateUsers = userBase;
          bindMounts = {
            "/var/lib/wealthfolio" = {
              hostPath = state;
              isReadOnly = false;
            };
            "/run/wealthfolio-key" = {
              hostPath = keyFile;
              isReadOnly = true;
            };
            "/run/wealthfolio-oidc.env" = {
              hostPath = config.sops.templates."wealthfolio-oidc.env".path;
              isReadOnly = true;
            };
            "${oidc.clientSecretFile}" = {
              hostPath = config.sops.secrets.wealthfolioOidcClientSecret.path;
              isReadOnly = true;
            };
          };
          serviceConfig.wealthfolio = {
            enable = true;
            address = "0.0.0.0";
            port = service.port;
            openFirewall = true;
            secretKeyFile = "/run/wealthfolio-key";
            inherit oidc;
            authTokenTtlMinutes = 1440;
            corsAllowOrigins = "https://${service.hostname}.${cfg.domain}";
            cookieSecure = "true";
          };
          extraConfig = {
            services.resolved.enable = true;
            users.groups.wealthfolio.gid = appUid;
            users.users.wealthfolio = {
              isSystemUser = true;
              uid = appUid;
              group = "wealthfolio";
            };
            systemd.services.wealthfolio = {
              environment = {
                TZ = "UTC";
                WF_MCP_ENABLED = "true";
              };
              serviceConfig = {
                DynamicUser = lib.mkForce false;
                User = "wealthfolio";
                Group = "wealthfolio";
                StateDirectoryMode = "0700";
                EnvironmentFile = "/run/wealthfolio-oidc.env";
              };
            };
          };
        };

        services.traefik = {
          staticConfigOptions.entryPoints.wealthfolio-mcp.address = "127.0.0.1:${toString service.port}";
          dynamicConfigOptions.http.routers.wealthfolio-mcp = {
            entryPoints = [ "wealthfolio-mcp" ];
            rule = "Path(`/mcp`)";
            service = "wealthfolio";
          };
        };

        # Snapshot every profile SQLite database online (VACUUM INTO + quick_check)
        # alongside the profile registry, secrets vault, and encryption key.
        # Publish the complete archive atomically.
        modules = {
          persistence.directories = [
            {
              directory = state;
              mode = "0700";
            }
          ];
        }
        // lib.optionalAttrs (options ? modules.backup.paths && options ? modules.backup.exports) {
          backup = {
            paths = [ backupDir ];
            exports.wealthfolio = {
              unit = "wealthfolio-backup.service";
            };
          };
        };

        systemd.services.wealthfolio-backup = {
          description = "Create consistent online Wealthfolio backup";
          path = with pkgs; [
            coreutils
            python3
            sqlite
            systemd
          ];
          serviceConfig = {
            Type = "oneshot";
            StateDirectory = "wealthfolio-backup";
            StateDirectoryMode = "0700";
            UMask = "0077";
            TimeoutStartSec = "15min";
          };
          script = ''
            set -euo pipefail
            systemctl --machine=wealthfolio is-active --quiet wealthfolio.service
            stage=$(mktemp -d /var/lib/wealthfolio-backup/stage.XXXXXXXX)
            cleanup() {
              rm -rf -- "$stage"
            }
            trap cleanup EXIT

            export WF_SRC="${state}"
            export WF_KEY=${lib.escapeShellArg keyFile}
            export WF_STAGE="$stage"
            PYTHONPATH=${../../scripts/backup} python3 ${./wealthfolio/backup.py}

            test -s "$stage/wealthfolio.tar"
            mkdir -p ${lib.escapeShellArg backupDir}
            mv -f "$stage/wealthfolio.tar" ${lib.escapeShellArg backupDir}/wealthfolio.tar
          '';
        };
      };
  };

  perSystem = { pkgs, ... }: {
    checks.wealthfolio-backup =
      pkgs.runCommandLocal "wealthfolio-backup"
        {
          nativeBuildInputs = [
            pkgs.python3
            pkgs.sqlite
          ];
        }
        ''
          export PYTHONPATH=${../../scripts/backup}
          PYTHONDONTWRITEBYTECODE=1 python3 ${./wealthfolio/test_backup.py} ${./wealthfolio/backup.py}
          touch "$out"
        '';
  };
}
