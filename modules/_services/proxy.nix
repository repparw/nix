{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.modules.services;
  domain = cfg.domain;
  servicesLib = import ./lib.nix { inherit lib pkgs; };
  serviceUrl = servicesLib.serviceUrl cfg config;
  ingressPolicy = import ./ingress-policy.nix { inherit lib; } {
    definitions = cfg.definitions;
    inherit domain;
    inherit serviceUrl;
  };
in
{
  sops.secrets = {
    cloudflare = {
      sopsFile = ../../secrets/proxy.sops.yaml;
      owner = config.users.users.repparw.name;
    };
  };

  # Glance brings up the host address for local probes. Hermes uses 443 on tailscale0.
  systemd.services.traefik.after = [ "container@glance.service" ];

  services.traefik = {
    enable = true;
    environmentFiles = [
      config.sops.secrets.cloudflare.path
    ];
    staticConfigOptions = {
      entryPoints = {
        websecure = {
          address = "${cfg.bridgePrefix}.1:443";
          asDefault = true;
          http = {
            tls.certResolver = "cloudflare";
          };
        };
      };

      api = {
        dashboard = false;
        debug = false;
      };
      certificatesResolvers.cloudflare.acme = {
        keyType = "EC256";
        email = "ubritos@gmail.com";
        dnsChallenge = {
          provider = "cloudflare";
          resolvers = [
            "1.1.1.1:53"
            "1.0.0.1:53"
          ];
        };
      };
    };
    dynamicConfigOptions = {
      tls.options.default.sniStrict = true;
      http = {
        inherit (ingressPolicy.traefik) routers middlewares services;
      };
    };
  };

}
