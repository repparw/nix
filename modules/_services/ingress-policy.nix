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
  authMiddleware =
    service:
    lib.optional (builtins.elem service.auth [
      "one_factor"
      "two_factor"
    ]) "authelia";
  publicTunnelRoute = hostname: {
    inherit hostname;
    auth = "bypass";
    healthcheck = null;
    bypass_paths = [ ];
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
        lib.optional (name == "paperless") "${paperSharePrefix}*"
        ++ lib.optionals (builtins.elem name apiServiceNames) (
          lib.concatMap (path: [
            path
            "${path}/*"
          ]) apiPrefixes
        )
        ++ lib.optional (healthcheck != null && authMiddleware service != [ ]) healthcheck;
    };
  mkRouter =
    name: service:
    {
      rule = "Host(`${service.hostname}.${domain}`)";
      service = name;
    }
    // lib.optionalAttrs (authMiddleware service != [ ]) {
      middlewares = authMiddleware service;
    };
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
      services = lib.mapAttrs tunnelRoute (removeAttrs routableDefinitions [ "jellyfin" ]) // {
        glance = publicTunnelRoute domain;
        grafana = publicTunnelRoute "grafana.${domain}";
        metrics = publicTunnelRoute "metrics.${domain}";
      };
    };

    traefik = {
      routers = lib.mapAttrs mkRouter routableDefinitions // {
        glance = {
          rule = "Host(`${domain}`)";
          service = "glance";
        };
      };
      middlewares = {
        authelia.forwardAuth = {
          address = "${serviceUrl "authelia"}/api/authz/forward-auth";
          trustForwardHeader = true;
          authResponseHeaders = [
            "Remote-User"
            "Remote-Groups"
            "Remote-Email"
            "Remote-Name"
          ];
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
