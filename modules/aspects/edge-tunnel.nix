{ lib, ... }:
let
  tunnelPort = 8443;
  cloudflaredUid = 349;
  identityTrustingBackends = [
    "miniflux"
    "paperless"
  ];
in
{
  den.aspects.edge-tunnel.nixos =
    { config, ... }:
    let
      traefikUser = config.systemd.services.traefik.serviceConfig.User;
      backendListeners =
        map
          (name: {
            addr = config.containers.${name}.localAddress;
            port = config.modules.services.definitions.${name}.port;
          })
          (
            builtins.filter (
              name: config.containers ? ${name} && config.containers.${name}.localAddress != null
            ) identityTrustingBackends
          );
      backendOutputRules = lib.concatMapStrings (
        { addr, port }:
        ''
          ip daddr ${addr} tcp dport ${toString port} ct state established,related accept
          ip daddr ${addr} tcp dport ${toString port} meta skuid "${traefikUser}" accept
          ip daddr ${addr} tcp dport ${toString port} counter reject with tcp reset
        ''
      ) backendListeners;
    in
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

      # Build-time `nft --check` runs in a sandbox without the host's /etc/passwd
      # entry for traefik (which keeps its dynamically allocated UID on epsilon).
      networking.nftables.preCheckRuleset = lib.mkIf (backendListeners != [ ]) ''
        sed 's/meta skuid "${traefikUser}"/meta skuid 0/g' -i ruleset.conf
      '';

      # Only cloudflared may reach Traefik's tunnel entrypoint, and only Traefik
      # may reach container HTTP listeners that trust proxy identity headers.
      networking.nftables.tables.edge-tunnel = {
        family = "inet";
        content = ''
          chain output {
            type filter hook output priority filter; policy accept;
            ip daddr 127.0.0.1 tcp dport ${toString tunnelPort} ct state established,related accept
            ip daddr 127.0.0.1 tcp dport ${toString tunnelPort} meta skuid ${toString config.users.users.cloudflared.uid} accept
            ip daddr 127.0.0.1 tcp dport ${toString tunnelPort} counter reject with tcp reset
          ${backendOutputRules}}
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
