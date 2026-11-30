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
  paperShareRules = lib.optional (hasServiceHost "paperless") {
    domain = [ (serviceHost "paperless") ];
    resources = [ "^/share/.*$" ];
    policy = "bypass";
  };
  apiBypassRules = lib.optional (apiServiceNames != [ ]) {
    domain = map serviceHost apiServiceNames;
    resources = [
      "^/api([/?].*)?$"
      "^/v1([/?].*)?$"
    ];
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
