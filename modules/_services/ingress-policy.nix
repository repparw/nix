{ lib }:
{
  definitions,
  domain,
  serviceUrl,
}:
let
  routableDefinitions = lib.filterAttrs (_: service: service.hostname != null) definitions;
  proxyableDefinitions = lib.filterAttrs (_: service: service.port != null) definitions;
  unsupportedExternal = lib.attrNames (
    lib.filterAttrs (_: service: service.auth == "external") definitions
  );
  serviceHost = name: "${definitions.${name}.hostname}.${domain}";
  protected =
    service:
    builtins.elem service.auth [
      "one_factor"
      "two_factor"
    ];
  publicTunnelRoute = hostname: {
    inherit hostname;
    auth = "bypass";
    healthcheck = null;
    bypass_paths = [ ];
  };
  tunnelApiPaths = {
    paperless = [
      "/api/*"
      "/share/*"
    ];
    miniflux = [ "/v1/*" ];
  };
  tunnelRoute =
    name: service:
    let
      healthcheck = service.healthcheck or null;
    in
    {
      hostname = serviceHost name;
      inherit (service) auth;
      inherit healthcheck;
      bypass_paths =
        (tunnelApiPaths.${name} or [ ])
        ++ lib.optional (healthcheck != null && protected service) healthcheck;
    };
  mkRouter =
    name: service:
    {
      rule =
        "Host(`${service.hostname}.${domain}`)"
        + lib.optionalString (protected service) (
          " && HeaderRegexp(`Cf-Access-Jwt-Assertion`, `.+`)"
          + (
            if name == "miniflux" then
              " && Header(`Cf-Access-Authenticated-User-Email`, `ubritos@gmail.com`)"
            else
              " && HeaderRegexp(`Cf-Access-Authenticated-User-Email`, `.+`)"
          )
        );
      service = name;
    }
    // lib.optionalAttrs (protected service) {
      priority = 100;
      entryPoints = [ "tunnel" ];
    }
    // lib.optionalAttrs (name == "miniflux" && protected service) {
      middlewares = [ "miniflux-user" ];
    };
  healthcheckWebsecureRouters =
    lib.mapAttrs'
      (
        name: service:
        lib.nameValuePair "${name}-healthcheck" {
          entryPoints = [ "websecure" ];
          rule = "Host(`${service.hostname}.${domain}`) && Path(`${service.healthcheck}`)";
          service = name;
          middlewares = [ "strip-access-headers" ];
        }
      )
      (
        lib.filterAttrs (
          _: service: service.hostname != null && (service.healthcheck or null) != null && protected service
        ) definitions
      );
  bypassRouters =
    lib.mapAttrs'
      (
        name: service:
        let
          paths = (tunnelRoute name service).bypass_paths;
          pathRule =
            path:
            if lib.hasSuffix "/*" path then "PathPrefix(`${lib.removeSuffix "*" path}`)" else "Path(`${path}`)";
        in
        lib.nameValuePair "${name}-bypass" {
          entryPoints = [ "tunnel" ];
          rule = "Host(`${serviceHost name}`) && (${lib.concatMapStringsSep " || " pathRule paths})";
          priority = 200;
          service = name;
          middlewares = [ "strip-access-headers" ];
        }
      )
      (
        lib.filterAttrs (
          name: service: protected service && (tunnelRoute name service).bypass_paths != [ ]
        ) routableDefinitions
      );
  mkBackend = name: {
    loadBalancer.servers = [ { url = serviceUrl name; } ];
  };
in
if unsupportedExternal != [ ] then
  throw "external ingress policy requires an explicit strategy: ${lib.concatStringsSep ", " unsupportedExternal}"
else
  {
    tunnel = {
      services = {
        glance = publicTunnelRoute domain;
        grafana = publicTunnelRoute "grafana.${domain}";
        metrics = publicTunnelRoute "metrics.${domain}";
      }
      // lib.mapAttrs tunnelRoute (removeAttrs routableDefinitions [ "jellyfin" ]);
    };

    traefik = {
      routers =
        lib.mapAttrs mkRouter routableDefinitions
        // healthcheckWebsecureRouters
        // bypassRouters
        // {
          glance = {
            rule = "Host(`${domain}`)";
            service = "glance";
          };
        };
      middlewares = {
        miniflux-user.headers.customRequestHeaders."Remote-User" = "repparw";
        strip-access-headers.headers.customRequestHeaders = {
          "CF-Access-Client-Id" = "";
          "CF-Access-Client-Secret" = "";
          "Cf-Access-Authenticated-User-Email" = "";
          "Remote-User" = "";
          "Cf-Access-Jwt-Assertion" = "";
        };
      };
      services = lib.mapAttrs (name: _: mkBackend name) proxyableDefinitions;
    };
  }
