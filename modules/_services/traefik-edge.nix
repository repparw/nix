{ config, lib, ... }:
{
  sops.secrets.cloudflare.sopsFile = ../../secrets/proxy.sops.yaml;

  services.traefik = {
    enable = true;
    environmentFiles = [ config.sops.secrets.cloudflare.path ];
    staticConfigOptions = {
      entryPoints.websecure = {
        address = lib.mkDefault ":443";
        http.tls.certResolver = "cloudflare";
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
    dynamicConfigOptions.tls.options.default.sniStrict = true;
  };
}
