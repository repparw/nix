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
  healthcheckBypassMatches = lib.all (
    name:
    let
      service = definitions.${name};
    in
    service.healthcheck == null
    || service.auth == "bypass"
    || service.hostname == null
    || builtins.elem service.healthcheck epsilonPolicy.tunnel.services.${name}.bypass_paths
  ) (lib.attrNames definitions);

  validationMatches =
    builtins.all (result: !result.success) invalidDefinitions && !duplicateHostnames.success;

  rss = epsilon.services.traefik.dynamicConfigOptions.http;
  rssConfig = epsilon.containers.miniflux.config.services.miniflux.config;
  protectedNames = lib.attrNames (
    lib.filterAttrs (
      _: service:
      service.hostname != null
      && builtins.elem service.auth [
        "one_factor"
        "two_factor"
      ]
    ) definitions
  );
  protectedRouterMatches =
    routers: name:
    let
      router = routers.${name};
      emailRule =
        if name == "miniflux" then
          "Header(`Cf-Access-Authenticated-User-Email`, `ubritos@gmail.com`)"
        else
          "HeaderRegexp(`Cf-Access-Authenticated-User-Email`, `.+`)";
    in
    router.entryPoints == [ "tunnel" ]
    && lib.hasInfix "HeaderRegexp(`Cf-Access-Jwt-Assertion`, `.+`)" router.rule
    && lib.hasInfix emailRule router.rule
    && router.middlewares == [ (if name == "miniflux" then "miniflux-user" else "strip-remote-user") ];
  rssIdentityMatches =
    rss.middlewares.miniflux-user.headers.customRequestHeaders.${rssConfig.AUTH_PROXY_HEADER}
    == "repparw"
    &&
      rss.middlewares.strip-remote-user.headers.customRequestHeaders.${rssConfig.AUTH_PROXY_HEADER} == ""
    &&
      rss.middlewares.strip-access-headers.headers.customRequestHeaders.${rssConfig.AUTH_PROXY_HEADER}
      == ""
    && rss.routers.miniflux-healthcheck.middlewares == [ "strip-access-headers" ]
    && rssConfig.AUTH_PROXY_USER_CREATION == 0
    && rssConfig.TRUSTED_REVERSE_PROXY_NETWORKS == "${epsilon.containers.miniflux.hostAddress}/32";
  ingressPolicyMatches =
    rssIdentityMatches
    && !(matrixPolicy.traefik.routers.bypass ? middlewares)
    && lib.all (protectedRouterMatches matrixPolicy.traefik.routers) [
      "one"
      "two"
    ]
    && protectedNames != [ ]
    && lib.all (protectedRouterMatches rss.routers) protectedNames
    &&
      epsilon.services.traefik.dynamicConfigOptions.http.routers.paperless-bypass.middlewares == [
        "strip-access-headers"
      ]
    &&
      epsilon.services.traefik.dynamicConfigOptions.http.middlewares.strip-access-headers.headers.customRequestHeaders."Cf-Access-Authenticated-User-Email"
      == ""
    && matrixPolicy.tunnel.services.bypass.auth == "bypass"
    && matrixPolicy.tunnel.services.one.auth == "one_factor"
    && matrixPolicy.tunnel.services.two.auth == "two_factor"
    && !unsupportedExternal.success
    && !(sparsePolicy.tunnel.services ? paperless)
    && !(epsilonPolicy.tunnel.services ? authelia)
    && !(epsilonPolicy.tunnel.services ? jellyfin)
    && healthcheckBypassMatches;

  remoteConnector = epsilon.systemd.services.cloudflared-tunnel-epsilon-edge-remote.serviceConfig;
  tunnelRoutingMatches =
    !(epsilon.systemd.services ? cloudflared-tunnel-epsilon-edge)
    && remoteConnector.User == "cloudflared"
    && remoteConnector.Group == "cloudflared"
    && lib.hasInfix "--disable-path-normalization=false" remoteConnector.ExecStart
    && lib.hasInfix "--token-file %d/token" remoteConnector.ExecStart
    &&
      lib.all
        (
          name:
          let
            routers = epsilon.services.traefik.dynamicConfigOptions.http.routers;
            bypass = routers."${name}-bypass";
          in
          bypass.priority > routers.${name}.priority
          && bypass.entryPoints == [ "tunnel" ]
          && bypass.middlewares == [ "strip-access-headers" ]
        )
        [
          "prowlarr"
          "paperless"
          "miniflux"
          "wealthfolio"
        ]
    && epsilon.services.traefik.staticConfigOptions.entryPoints.tunnel.address == "127.0.0.1:8443"
    && !epsilon.services.ddclient.enable;

  hardeningMatches =
    epsilon.services.traefik.staticConfigOptions.api.dashboard == false
    && epsilon.services.traefik.staticConfigOptions.api.debug == false
    && epsilon.containers.paperless.forwardPorts == [ ]
    && remoteConnector.RestrictSUIDSGID == true
    && remoteConnector.CapabilityBoundingSet == "";

  expected =
    fleetRegistryMatches
    && validationMatches
    && ingressPolicyMatches
    && tunnelRoutingMatches
    && hardeningMatches;
  matcherReport = builtins.toJSON {
    r = fleetRegistryMatches;
    v = validationMatches;
    i = ingressPolicyMatches;
    t = tunnelRoutingMatches;
    h = hardeningMatches;
  };
in
assert expected || throw matcherReport;
pkgs.runCommand "check-service-definitions" { } ''
  echo "service definitions: valid derivation and invalid combination verified" > $out
  echo "matchers: ${matcherReport}" >> $out
''
