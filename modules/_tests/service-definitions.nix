{
  inputs,
  lib,
  pkgs,
  registrationType,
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

  acceptsRegistration =
    registration:
    let
      evaluated = lib.evalModules {
        modules = [
          {
            options.registration = lib.mkOption { type = registrationType; };
            config.registration = registration;
          }
        ];
      };
    in
    (builtins.tryEval (builtins.deepSeq evaluated.config.registration true)).success;
  validRegistration = {
    name = "example";
    definition = {
      port = 8000;
      backupRelativePath = "paper/export";
    };
  };
  validExternalBackupRegistration = {
    name = "example";
    definition = {
      port = 8000;
      backup.path = "/var/lib/example";
    };
  };
  unexpectedRegistrations = builtins.filter acceptsRegistration (
    map (lib.recursiveUpdate validRegistration) [
      { name = ""; }
      { monitr = true; }
      { definition.host = "mu"; }
      { definition.port = "8000"; }
      { definition.backup.path = "/var/lib/example"; }
      {
        definition = {
          backup.path = "relative/path";
          backupRelativePath = null;
        };
      }
      { definition.backupRelativePath = "../other"; }
      { definition.backupRelativePath = "/other"; }
      { definition.backupRelativePath = "."; }
      { definition.backupRelativePath = "./paper/export"; }
      { definition.backupRelativePath = "paper/export/"; }
      { definition.backupRelativePath = "paper//export"; }
      { definition.backupRelativePath = "   "; }
      { definition.backupRelativePath = "paper\nexport"; }
    ]
    ++ [ { name = "example"; } ]
  );

  evalDefinitions =
    services:
    let
      evaluated = lib.evalModules {
        modules = [
          ../_services/service-definitions.nix
          {
            modules.services.hostAddresses.example = "192.0.2.1";
            modules.services.definitions = lib.mapAttrs (_: service: { host = "example"; } // service) services;
          }
        ];
      };
    in
    builtins.tryEval (builtins.deepSeq evaluated.config.modules.services.definitions true);
  invalidDefinitions = map (invalid: evalDefinitions { inherit invalid; }) [
    { host = "unknown"; }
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
  duplicateHostnames = evalDefinitions {
    first = {
      hostname = "same";
      port = 8080;
    };
    second = {
      hostname = "same";
      port = 8081;
    };
  };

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
    (evalDefinitions { valid.port = 8080; }).success
    && builtins.all (result: !result.success) invalidDefinitions
    && !duplicateHostnames.success;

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

  glanceListenerMatches =
    epsilon.services.traefik.staticConfigOptions.entryPoints.websecure.address
    == "${epsilon.containers.glance.hostAddress}:443"
    && builtins.elem "container@glance.service" epsilon.systemd.services.traefik.after;

  expected =
    fleetRegistryMatches
    && validationMatches
    && ingressPolicyMatches
    && headerContractMatches
    && glanceListenerMatches;
  matcherReport = builtins.toJSON {
    r = fleetRegistryMatches;
    v = validationMatches;
    i = ingressPolicyMatches;
    h = headerContractMatches;
    g = glanceListenerMatches;
  };
in
assert acceptsRegistration validRegistration;
assert acceptsRegistration validExternalBackupRegistration;
assert
  unexpectedRegistrations == [ ]
  || throw "accepted invalid service registrations: ${builtins.toJSON unexpectedRegistrations}";
assert expected || throw matcherReport;
pkgs.runCommandLocal "check-service-definitions" { } ''
  echo "service definitions: valid derivation and invalid combination verified" > $out
  echo "matchers: ${matcherReport}" >> $out
''
