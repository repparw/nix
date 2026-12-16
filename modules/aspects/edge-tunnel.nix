{ lib, ... }:
{
  den.aspects.edge-tunnel.nixos =
    { config, ... }:
    let
      cfg = config.modules.services;
      names = [
        cfg.domain
      ]
      ++ lib.mapAttrsToList (_: service: "${service.hostname}.${cfg.domain}") (
        lib.filterAttrs (name: service: service.hostname != null && name != "jellyfin") cfg.definitions
      )
      ++ [
        "grafana.${cfg.domain}"
        "metrics.${cfg.domain}"
      ];
    in
    {
      sops.secrets.cloudflareTunnelCredentials = {
        sopsFile = ../../secrets/proxy.sops.yaml;
        restartUnits = [ "cloudflared-tunnel-epsilon-edge.service" ];
      };

      sops.secrets.cloudflareRemoteTunnelToken = {
        sopsFile = ../../secrets/epsilon/cloudflare-tunnel.sops.yaml;
        restartUnits = [ "cloudflared-tunnel-epsilon-edge-remote.service" ];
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

      services.cloudflared = {
        enable = true;
        tunnels.epsilon-edge = {
          credentialsFile = config.sops.secrets.cloudflareTunnelCredentials.path;
          default = "http_status:404";
          ingress = builtins.listToAttrs (
            map (hostname: {
              name = hostname;
              value = {
                service = "https://127.0.0.1:8443";
                originRequest.originServerName = hostname;
              };
            }) names
          );
        };
      };

      services.traefik.staticConfigOptions.entryPoints.tunnel = {
        address = "127.0.0.1:8443";
        asDefault = true;
        forwardedHeaders.trustedIPs = [ "127.0.0.1/32" ];
        http.tls.certResolver = "cloudflare";
      };
      systemd.services.cloudflared-tunnel-epsilon-edge.after = [ "traefik.service" ];
    };
}
