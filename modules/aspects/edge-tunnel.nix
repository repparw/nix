{ lib, ... }:
{
  den.aspects.edge-tunnel.nixos =
    { config, ... }:
    let
      tunnelPort = "8443";
    in
    {
      sops.secrets.cloudflareRemoteTunnelToken = {
        sopsFile = ../../secrets/epsilon/cloudflare-tunnel.sops.yaml;
        restartUnits = [ "cloudflared-tunnel-epsilon-edge-remote.service" ];
      };

      # nftables must resolve the connector's UID before the service starts.
      users.users.cloudflared = {
        isSystemUser = true;
        group = "cloudflared";
      };
      users.groups.cloudflared = { };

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
          User = "cloudflared";
          LoadCredential = "token:${config.sops.secrets.cloudflareRemoteTunnelToken.path}";
          ExecStart = "${lib.getExe config.services.cloudflared.package} tunnel --no-autoupdate --disable-path-normalization=false run --token-file %d/token";
          Restart = "on-failure";
          RestartSec = "10s";
          CPUWeight = 500;
          IOWeight = 500;
          MemoryLow = "256M";
        };
      };

      # Only the connector validates Access tokens before forwarding to Traefik.
      networking.nftables.tables.edge-tunnel = {
        family = "inet";
        content = ''
          chain output {
            type filter hook output priority filter; policy accept;
            ip daddr 127.0.0.1 tcp dport ${tunnelPort} meta skuid "cloudflared" accept
            ip daddr 127.0.0.1 tcp dport ${tunnelPort} reject with tcp reset
          }
        '';
      };
      # nft resolves UIDs even during --check, before host users exist.
      networking.nftables.preCheckRuleset = ''
        sed -i 's/skuid "cloudflared"/skuid 0/g' ruleset.conf
      '';

      services.traefik.staticConfigOptions.entryPoints.tunnel = {
        address = "127.0.0.1:${tunnelPort}";
        asDefault = true;
        forwardedHeaders.trustedIPs = [ "127.0.0.1/32" ];
        http.tls.certResolver = "cloudflare";
      };
    };
}
