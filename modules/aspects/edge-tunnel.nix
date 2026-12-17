{ lib, ... }:
let
  tunnelPort = 8443;
  cloudflaredUid = 349;
in
{
  den.aspects.edge-tunnel.nixos =
    { config, ... }:
    {
      sops.secrets.cloudflareRemoteTunnelToken = {
        sopsFile = ../../secrets/epsilon/cloudflare-tunnel.sops.yaml;
        restartUnits = [ "cloudflared-tunnel-epsilon-edge-remote.service" ];
      };

      users.users.cloudflared = {
        isSystemUser = true;
        uid = cloudflaredUid;
        group = "cloudflared";
      };
      users.groups.cloudflared.gid = cloudflaredUid;

      systemd.services.cloudflared-tunnel-epsilon-edge-remote = {
        description = "Cloudflare Tunnel for remotely managed Epsilon ingress";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [
          "network-online.target"
          "traefik.service"
        ];
        serviceConfig = {
          User = "cloudflared";
          Group = "cloudflared";
          LoadCredential = "token:${config.sops.secrets.cloudflareRemoteTunnelToken.path}";
          ExecStart = "${lib.getExe config.services.cloudflared.package} tunnel --no-autoupdate --disable-path-normalization=false run --token-file %d/token";
          Restart = "on-failure";
          RestartSec = "10s";
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          LockPersonality = true;
        };
      };

      # Only the cloudflared connector may reach Traefik's tunnel entrypoint.
      # Protected routers bind exclusively to this entrypoint and rely on
      # cloudflared's per-application Cloudflare Access JWT/AUD validation.
      networking.nftables.tables.edge-tunnel = {
        family = "inet";
        content = ''
          chain output {
            type filter hook output priority filter; policy accept;
            ip daddr 127.0.0.1 tcp dport ${toString tunnelPort} ct state established,related accept
            ip daddr 127.0.0.1 tcp dport ${toString tunnelPort} meta skuid ${toString config.users.users.cloudflared.uid} accept
            ip daddr 127.0.0.1 tcp dport ${toString tunnelPort} counter reject with tcp reset
          }
        '';
      };

      services.traefik.staticConfigOptions.entryPoints.tunnel = {
        address = "127.0.0.1:${toString tunnelPort}";
        asDefault = true;
        forwardedHeaders.trustedIPs = [ "127.0.0.1/32" ];
        http.tls.certResolver = "cloudflare";
      };
    };
}
