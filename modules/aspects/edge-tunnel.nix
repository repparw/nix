{ lib, ... }:
{
  den.aspects.edge-tunnel.nixos =
    { config, pkgs, ... }:
    let
      accessCfg = config.modules.edge-tunnel.access;
      servicesCfg = config.modules.services;
      cfAccessAuthPkg = (import ../_services/cf-access-auth/_package.nix { inherit pkgs; }).package;
      protectedServices = lib.filterAttrs (
        _: service:
        service.hostname != null
        && builtins.elem service.auth [
          "one_factor"
          "two_factor"
        ]
      ) servicesCfg.definitions;
      policyFile = pkgs.writeText "cf-access-auth-policy.json" (
        builtins.toJSON {
          teamDomain = "https://${accessCfg.teamName}.cloudflareaccess.com";
          services = lib.mapAttrs (
            name: service:
            {
              hostname = "${service.hostname}.${servicesCfg.domain}";
            }
            // lib.optionalAttrs (accessCfg.audiences ? ${name}) {
              audience = accessCfg.audiences.${name};
            }
            // lib.optionalAttrs (name == "miniflux") {
              remoteUserMap = {
                "ubritos@gmail.com" = "repparw";
              };
            }
          ) protectedServices;
        }
      );
      execArgs = [
        "${lib.getExe' cfAccessAuthPkg "cf-access-auth"}"
        "--listen=${accessCfg.listenAddress}"
        "--config=${policyFile}"
        "--jwks-cache-ttl=${accessCfg.jwksCacheTTL}"
        "--jwks-min-refresh=${accessCfg.jwksMinRefreshInterval}"
      ]
      ++ lib.optional (accessCfg.audiencesFile != null) "--audiences-file=%d/audiences";
    in
    {
      options.modules.edge-tunnel.access = {
        teamName = lib.mkOption {
          type = lib.types.str;
          default = "repparw";
          description = "Cloudflare Zero Trust team name (<team>.cloudflareaccess.com) for Access JWT verification.";
        };
        listenAddress = lib.mkOption {
          type = lib.types.str;
          default = "127.0.0.1:4181";
          description = "Loopback listen address for the Traefik ForwardAuth JWT verifier.";
        };
        audiences = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = { };
          description = "Per-service Cloudflare Access application AUD tags keyed by service name.";
        };
        audiencesFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = "Optional runtime JSON file (e.g. SOPS secret from `tofu output -json service_access_audiences`) mapping protected service names to Cloudflare Access AUD tags.";
        };
        jwksCacheTTL = lib.mkOption {
          type = lib.types.str;
          default = "1h";
          description = "Duration to cache Cloudflare Access JWKS keys locally.";
        };
        jwksMinRefreshInterval = lib.mkOption {
          type = lib.types.str;
          default = "30s";
          description = "Minimum interval between JWKS refresh attempts on unknown key IDs.";
        };
      };

      config = {
        sops.secrets.cloudflareRemoteTunnelToken = {
          sopsFile = ../../secrets/epsilon/cloudflare-tunnel.sops.yaml;
          restartUnits = [ "cloudflared-tunnel-epsilon-edge-remote.service" ];
        };

        systemd.services.cf-access-auth = {
          description = "Cloudflare Access JWT verifier for Traefik ForwardAuth";
          wantedBy = [ "multi-user.target" ];
          before = [ "traefik.service" ];
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          serviceConfig = {
            DynamicUser = true;
            ExecStart = lib.concatStringsSep " " execArgs;
            Restart = "on-failure";
            RestartSec = "5s";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            PrivateDevices = true;
            RestrictNamespaces = true;
            LockPersonality = true;
            MemoryDenyWriteExecute = true;
          }
          // lib.optionalAttrs (accessCfg.audiencesFile != null) {
            LoadCredential = "audiences:${accessCfg.audiencesFile}";
          };
        };

        systemd.services.cloudflared-tunnel-epsilon-edge-remote = {
          description = "Cloudflare Tunnel for remotely managed Epsilon ingress";
          wantedBy = [ "multi-user.target" ];
          wants = [ "network-online.target" ];
          after = [
            "network-online.target"
            "traefik.service"
          ];
          serviceConfig = {
            DynamicUser = true;
            LoadCredential = "token:${config.sops.secrets.cloudflareRemoteTunnelToken.path}";
            ExecStart = "${lib.getExe config.services.cloudflared.package} tunnel --no-autoupdate --disable-path-normalization=false run --token-file %d/token";
            Restart = "on-failure";
            RestartSec = "10s";
          };
        };

        services.traefik.staticConfigOptions.entryPoints.tunnel = {
          address = "127.0.0.1:8443";
          asDefault = true;
          forwardedHeaders.trustedIPs = [ "127.0.0.1/32" ];
          http.tls.certResolver = "cloudflare";
        };
      };
    };
}
