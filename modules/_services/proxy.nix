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
  imports = [ ./traefik-edge.nix ];

  sops.secrets.cloudflare.owner = config.users.users.repparw.name;

  services.traefik = {
    staticConfigOptions = {
      entryPoints.websecure.asDefault = true;
      api = {
        dashboard = false;
        debug = false;
      };
    };
    dynamicConfigOptions.http = {
      inherit (ingressPolicy.traefik) routers middlewares services;
    };
  };
}
