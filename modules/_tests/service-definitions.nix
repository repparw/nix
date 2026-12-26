{
  inputs,
  lib,
  pkgs,
}:
let
  alpha = inputs.self.nixosConfigurations.alpha.config;
  pi = inputs.self.nixosConfigurations.pi.config;
  epsilon = inputs.self.nixosConfigurations.epsilon.config;
  domain = alpha.modules.services.domain;
  definitions = alpha.modules.services.definitions // epsilon.modules.services.definitions;
  registryNames = config: lib.attrNames config.modules.services.definitions;
  fleetRegistryMatches =
    registryNames alpha == registryNames pi && registryNames alpha == registryNames epsilon;

  evalDefinition =
    definition:
    builtins.tryEval (
      (lib.evalModules {
        modules = [
          ../_services/service-definitions.nix
          { modules.services.definitions.invalid = definition; }
        ];
      }).config.modules.services.definitions.invalid
    );
  invalidDefinitions = map evalDefinition [
    {
      hostname = "routed";
    }
    {
      monitor = true;
      port = 8080;
    }
    {
      hostname = "monitored";
      monitor = true;
    }
    {
      hostname = "";
      port = 8080;
    }
    {
      hostname = "invalid.example";
      port = 8080;
    }
    {
      healthcheck = "/healthcheck";
    }
  ];
  duplicateHostnames = builtins.tryEval (
    (lib.evalModules {
      modules = [
        ../_services/service-definitions.nix
        {
          modules.services.definitions = {
            first = {
              hostname = "same";
              port = 8080;
            };
            second = {
              hostname = "same";
              port = 8081;
            };
          };
        }
      ];
    }).config.modules.services.definitions
  );

  mkIngressPolicy = import ../_services/ingress-policy.nix { inherit lib; };
  serviceUrl = name: "http://${name}";
  matrixPolicy = mkIngressPolicy {
    domain = "example.test";
    inherit serviceUrl;
    definitions = {
      bypass = {
        hostname = "bypass";
        port = 1000;
        auth = "bypass";
      };
      one = {
        hostname = "one";
        port = 1001;
        auth = "one_factor";
      };
      two = {
        hostname = "two";
        port = 1002;
        auth = "two_factor";
      };
    };
  };
  unsupportedExternal = builtins.tryEval (
    (mkIngressPolicy {
      domain = "example.test";
      inherit serviceUrl;
      definitions.unsupported = {
        hostname = "unsupported";
        port = 1003;
        auth = "external";
      };
    }).traefik
  );
  sparsePolicy = mkIngressPolicy {
    domain = "example.test";
    inherit serviceUrl;
    definitions.paperless = {
      hostname = null;
      port = null;
      auth = "bypass";
    };
  };

  epsilonPolicy = mkIngressPolicy {
    inherit definitions domain serviceUrl;
  };
  localHealthchecksMatch = lib.all (
    name:
    let
      service = definitions.${name};
      router = http.routers."${name}-healthcheck";
    in
    service.healthcheck == null
    || service.auth == "bypass"
    || service.hostname == null
    || (
      router.entryPoints == [ "websecure" ]
      && router.middlewares == [ "strip-access-headers" ]
      && !(builtins.elem service.healthcheck epsilonPolicy.tunnel.services.${name}.bypass_paths)
    )
  ) (lib.attrNames definitions);

  validationMatches =
    builtins.all (result: !result.success) invalidDefinitions && !duplicateHostnames.success;

  http = epsilon.services.traefik.dynamicConfigOptions.http;
  rssConfig = epsilon.containers.miniflux.config.services.miniflux.config;
  bypasses = lib.filterAttrs (
    _: route: route.auth != "bypass" && route.bypass_paths != [ ]
  ) epsilonPolicy.tunnel.services;

  # Cross-module header contract: Traefik and Miniflux must agree on the
  # proxy-auth header, and bypass/healthcheck routes must strip both Access
  # identity headers and the injected proxy header.
  headerContractMatches =
    http.middlewares.miniflux-user.headers.customRequestHeaders ? ${rssConfig.AUTH_PROXY_HEADER}
    &&
      http.middlewares.strip-access-headers.headers.customRequestHeaders.${rssConfig.AUTH_PROXY_HEADER}
      == ""
    &&
      http.middlewares.strip-access-headers.headers.customRequestHeaders."Cf-Access-Authenticated-User-Email"
      == ""
    && lib.all (
      name:
      let
        bypass = http.routers."${name}-bypass";
      in
      bypass.priority > http.routers.${name}.priority
      && bypass.entryPoints == [ "tunnel" ]
      && bypass.middlewares == [ "strip-access-headers" ]
    ) (lib.attrNames bypasses);

  ingressPolicyMatches =
    !(matrixPolicy.traefik.routers.bypass ? middlewares)
    &&
      lib.all
        (
          router:
          !(router ? middlewares)
          && lib.hasInfix "Cf-Access-Jwt-Assertion" router.rule
          && lib.hasInfix "Cf-Access-Authenticated-User-Email" router.rule
        )
        [
          matrixPolicy.traefik.routers.one
          matrixPolicy.traefik.routers.two
        ]
    && matrixPolicy.traefik.routers.one.entryPoints == [ "tunnel" ]
    && matrixPolicy.traefik.routers.two.entryPoints == [ "tunnel" ]
    && matrixPolicy.tunnel.services.bypass.auth == "bypass"
    && matrixPolicy.tunnel.services.one.auth == "one_factor"
    && matrixPolicy.tunnel.services.two.auth == "two_factor"
    && !unsupportedExternal.success
    && !(sparsePolicy.tunnel.services ? paperless)
    && localHealthchecksMatch;

  traefikEdgeMatches =
    pi.services.traefik.staticConfigOptions.entryPoints.websecure.address == ":443"
    && epsilon.sops.secrets.cloudflare.owner == epsilon.users.users.repparw.name
    && pi.sops.secrets.cloudflare.owner == null
    && !(epsilon.services.traefik.staticConfigOptions.certificatesResolvers.cloudflare.acme ? storage)
    && pi.services.traefik.staticConfigOptions.certificatesResolvers.cloudflare.acme ? storage;

  glanceListenerMatches =
    epsilon.services.traefik.staticConfigOptions.entryPoints.websecure.address
    == "${epsilon.containers.glance.hostAddress}:443"
    && builtins.elem "container@glance.service" epsilon.systemd.services.traefik.after;

  expected =
    fleetRegistryMatches
    && validationMatches
    && ingressPolicyMatches
    && headerContractMatches
    && traefikEdgeMatches
    && glanceListenerMatches;
  matcherReport = builtins.toJSON {
    r = fleetRegistryMatches;
    v = validationMatches;
    i = ingressPolicyMatches;
    h = headerContractMatches;
    e = traefikEdgeMatches;
    g = glanceListenerMatches;
  };
in
assert expected || throw matcherReport;
pkgs.runCommandLocal "check-service-definitions" { } ''
  echo "service definitions: valid derivation and invalid combination verified" > $out
  echo "matchers: ${matcherReport}" >> $out
''
