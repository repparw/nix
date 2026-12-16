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
  hasServiceHost = name: builtins.hasAttr name definitions && definitions.${name}.hostname != null;
  serviceHost = name: "${definitions.${name}.hostname}.${domain}";
  apiServiceNames = lib.filter hasServiceHost [
    "paperless"
    "miniflux"
  ];
  apiPrefixes = [
    "/api"
    "/v1"
  ];
  paperSharePrefix = "/share/";
  paperShareRules = lib.optional (hasServiceHost "paperless") {
    domain = [ (serviceHost "paperless") ];
    resources = [ "^${paperSharePrefix}.*$" ];
    policy = "bypass";
  };
  apiBypassRules = lib.optional (apiServiceNames != [ ]) {
    domain = map serviceHost apiServiceNames;
    resources = map (path: "^${path}([/?].*)?$") apiPrefixes;
    policy = "bypass";
  };
  healthcheckBypassRules =
    lib.mapAttrsToList
      (name: service: {
        domain = [ (serviceHost name) ];
        resources = [ "^${lib.escapeRegex service.healthcheck}([?].*)?$" ];
        policy = "bypass";
      })
      (
        lib.filterAttrs (
          _: service:
          (service.healthcheck or null) != null
          && service.hostname != null
          && builtins.elem service.auth [
            "one_factor"
            "two_factor"
          ]
        ) definitions
      );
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
        + lib.optionalString (protected service) " && HeaderRegexp(`Cf-Access-Jwt-Assertion`, `.+`) && HeaderRegexp(`Cf-Access-Authenticated-User-Email`, `.+`)";
      service = name;
    }
    // lib.optionalAttrs (protected service) {
      priority = 100;
      entryPoints = [ "tunnel" ];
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
  modeRules =
    lib.mapAttrsToList
      (
        _: service:
        {
          domain = [ "${service.hostname}.${domain}" ];
          policy = service.auth;
        }
        //
          lib.optionalAttrs
            (builtins.elem service.auth [
              "one_factor"
              "two_factor"
            ])
            {
              subject = [ "group:admins" ];
            }
      )
      (lib.filterAttrs (_: service: service.hostname != null && service.auth != "external") definitions);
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
        strip-access-headers.headers.customRequestHeaders = {
          "Cf-Access-Authenticated-User-Email" = "";
          "Remote-User" = "";
          "Cf-Access-Jwt-Assertion" = "";
        };
      };
      services = lib.mapAttrs (name: _: mkBackend name) proxyableDefinitions;
    };

    authelia = {
      default_policy = "deny";
      rules =
        paperShareRules
        ++ apiBypassRules
        ++ healthcheckBypassRules
        ++ modeRules
        ++ [
          {
            domain = [ "*.${domain}" ];
            subject = [ "group:admins" ];
            policy = "one_factor";
          }
        ];
    };
  }
