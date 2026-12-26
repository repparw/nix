{ lib, ... }:
{
  den.aspects.lan-edge.nixos =
    { config, pkgs, ... }:
    let
      servicesLib = import ../_services/lib.nix { inherit lib pkgs; };
      jellyfinHost = "Host(`${config.modules.services.definitions.jellyfin.hostname}.${config.modules.services.domain}`)";
    in
    {
      imports = [ ../_services/traefik-edge.nix ];

      networking.firewall = {
        extraInputRules = ''
          iifname "ve-*" tcp dport { 80, 443 } accept comment "containers -> local edge"
        '';
        interfaces.eth0.allowedTCPPorts = [
          80
          443
        ];
      };

      services.traefik = {
        staticConfigOptions = {
          entryPoints.websecure.address = ":443";
          certificatesResolvers.cloudflare.acme.storage = "/var/lib/traefik/acme.json";
        };
        dynamicConfigOptions.http = {
          routers.jellyfin = {
            rule = jellyfinHost;
            service = "jellyfin";
            tls.certResolver = "cloudflare";
            middlewares = [ "hsts" ];
          };
          routers.jellyfin-login = {
            rule = "${jellyfinHost} && PathPrefix(`/Users/AuthenticateByName`)";
            service = "jellyfin";
            tls.certResolver = "cloudflare";
            middlewares = [
              "hsts"
              "jellyfin-login-limit"
            ];
          };
          middlewares.hsts.headers.stsSeconds = 2592000;
          middlewares.jellyfin-login-limit.rateLimit = {
            average = 5;
            burst = 10;
            period = "1m";
          };
          services.jellyfin.loadBalancer.servers = [
            { url = servicesLib.serviceUrl config.modules.services config "jellyfin"; }
          ];
        };
      };
    };
}
