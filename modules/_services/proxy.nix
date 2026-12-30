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

  systemd.services.traefik = {
    after = [ "container@glance.service" ];
    serviceConfig = {
      CPUWeight = 500;
      IOWeight = 500;
      MemoryLow = "256M";
    };
  };

  services.traefik = {
    staticConfigOptions = {
      entryPoints.websecure = {
        address = "${cfg.bridgePrefix}.1:443";
        asDefault = true;
      };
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
