{ config, ... }:
{
  sops.secrets.cloudflare.sopsFile = ../../secrets/proxy.sops.yaml;

  services.traefik = {
    enable = true;
    environmentFiles = [ config.sops.secrets.cloudflare.path ];
    staticConfigOptions = {
      entryPoints.websecure.http.tls.certResolver = "cloudflare";
      certificatesResolvers.cloudflare.acme = {
        keyType = "EC256";
        email = "ubritos@gmail.com";
        dnsChallenge = {
          provider = "cloudflare";
          resolvers = [
            "9.9.9.9:53"
            "1.1.1.2:53"
          ];
        };
      };
    };
    dynamicConfigOptions.tls.options.default.sniStrict = true;
  };
}
