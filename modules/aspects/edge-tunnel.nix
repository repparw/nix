{ lib, ... }:
{
  den.aspects.edge-tunnel.nixos =
    { config, ... }:
    {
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

      services.traefik.staticConfigOptions.entryPoints.tunnel = {
        address = "127.0.0.1:8443";
        asDefault = true;
        forwardedHeaders.trustedIPs = [ "127.0.0.1/32" ];
        http.tls.certResolver = "cloudflare";
      };
    };
}
