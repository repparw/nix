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
    forwardAuthAddress = "http://${
      lib.attrByPath [ "modules" "edge-tunnel" "access" "listenAddress" ] "127.0.0.1:4181" config
    }";
  };
in
{
  sops.secrets = {
    cloudflare = {
      sopsFile = ../../secrets/proxy.sops.yaml;
      owner = config.users.users.repparw.name;
    };
  };

  services.traefik = {
    enable = true;
    environmentFiles = [
      config.sops.secrets.cloudflare.path
    ];
    staticConfigOptions = {
      entryPoints = {
        websecure = {
          address = ":443";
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
