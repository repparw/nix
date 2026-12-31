{ ... }:
{
  den.aspects.nixos-services.provides.wealthfolio = {
    service-registry = {
      name = "wealthfolio";
      definition = {
        hostname = "portfolio";
        backup.path = "/var/lib/wealthfolio-backup/current";
        port = 18089;
        auth = "two_factor";
        containerOctet = 7;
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
        clientId = "38d9d3931bea6c279a30fbafd7cb7daa3e7e13f77757372bd06e0303d3fcbea4";
        userBase = 458752;
        appUid = 1000;
        owner = toString (userBase + appUid);
        state = "/var/lib/private/wealthfolio";
        keyFile = config.sops.secrets.wealthfolioKey.path;
        oidcSubject = config.sops.placeholder.wealthfolioOidcSubject;
        backupDir = service.backup.path;
      in
      {
        sops.secrets =
          lib.genAttrs [ "wealthfolioKey" "wealthfolioOidcClientSecret" "wealthfolioOidcSubject" ]
            (_: {
              sopsFile = ../../../secrets + "/${config.networking.hostName}/wealthfolio.sops.yaml";
              uid = userBase;
              mode = "0400";
              restartUnits = [ "container@wealthfolio.service" ];
            });

        sops.templates."wealthfolio-oidc.env" = {
          content = "WF_OIDC_ALLOWED_SUBS=${oidcSubject}";
          uid = userBase;
          mode = "0400";
        };

        systemd.tmpfiles.rules = [ "d ${state} 0700 ${owner} ${owner} -" ];

        containers.wealthfolio = servicesLib.mkContainer {
          inherit cfg;
          privateUsers = userBase;
          # A fixed UID range leaves fresh container roots owned by host root by default.
          extraFlags = [ "--private-users-ownership=chown" ];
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
            "/run/wealthfolio-oidc-secret" = {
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
            oidc = {
              enable = true;
              issuerUrl = "https://repparw.cloudflareaccess.com/cdn-cgi/access/sso/oidc/${clientId}";
              inherit clientId;
              clientSecretFile = "/run/wealthfolio-oidc-secret";
              redirectUrl = "https://${service.hostname}.${cfg.domain}/api/v1/auth/oidc/callback";
              allowedSubs = [ oidcSubject ];
            };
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
                EnvironmentFile = "/run/wealthfolio-oidc.env";
                DynamicUser = lib.mkForce false;
                User = "wealthfolio";
                Group = "wealthfolio";
                StateDirectoryMode = "0700";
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
        // lib.optionalAttrs (options ? modules.backup.exports) {
          backup.exports.wealthfolio = servicesLib.backupUnit null "wealthfolio-backup.service";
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
            PYTHONPATH=${../../scripts/backup} python3 -P ${./wealthfolio/backup.py}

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
