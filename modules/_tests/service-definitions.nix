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

  inherit (import ../_services/lib.nix { inherit lib pkgs; }) mkContainer validContainerAddresses;
  validPair =
    address:
    validContainerAddresses "10.0.0" {
      first.localAddress = "10.0.0.2";
      second.localAddress = address;
    };
  addresses = host: lib.mapAttrs (_: container: container.localAddress) host.containers;
  withEarlierName =
    (inputs.self.nixosConfigurations.epsilon.extendModules {
      modules = [
        {
          modules.services.definitions.aardvark = {
            host = "epsilon";
            container = true;
          };
          containers.aardvark = mkContainer {
            cfg = epsilon.modules.services;
            extraOptions.localAddress = "${epsilon.modules.services.bridgePrefix}.254";
          };
        }
      ];
    }).config;

  acceptsRegistration =
    value:
    let
      registration = lib.mergeDefinitions [ "service-registry" ] registrationType [
        {
          file = "fixture";
          inherit value;
        }
      ];
    in
    (builtins.tryEval (builtins.deepSeq registration.mergedValue true)).success;
  acceptsDefinition =
    definition:
    acceptsRegistration {
      name = "example";
      inherit definition;
    };
  jellyfin =
    (import ../aspects/services/jellyfin.nix { inherit lib; })
    .den.aspects.nixos-services.provides.jellyfin.service-registry;

  accepts =
    services:
    (builtins.tryEval (
      (lib.evalModules {
        modules = [
          ../_services/service-definitions.nix
          {
            options.networking.hostName = lib.mkOption { default = "node"; };
            config.modules.services = {
              hostAddresses.node = "127.0.0.1";
              definitions = lib.mapAttrs (_: service: { host = "node"; } // service) services;
            };
          }
        ];
      }).config.modules.services.definitions
    )).success;
  route = {
    hostname = "app";
    port = 8080;
  };
  validationMatches =
    accepts { inherit route; }
    && !(accepts {
      first = route;
      second = route;
    })
    && lib.all (service: !(accepts { inherit service; })) [
      { hostname = "app"; }
      {
        monitor = true;
        port = 8080;
      }
      {
        healthcheck = "/health";
        port = 8080;
      }
      (route // { hostname = ""; })
      (route // { hostname = "invalid.example"; })
      (route // { host = "unknown"; })
    ];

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

in
assert acceptsRegistration jellyfin;
assert !acceptsRegistration { name = "example"; };
assert !acceptsDefinition { host = "pi"; };
assert
  !acceptsDefinition {
    backup.path = "/srv/example";
    backupRelativePath = "data";
  };
assert !acceptsDefinition { backupRelativePath = "a/../b"; };
assert !acceptsDefinition { backup.path = "/srv/../outside"; };
assert validPair "10.0.0.254";
assert lib.all (address: !validPair address) [
  null
  "10.0.0.1"
  "10.0.0.2"
  "10.0.0.255"
  "10.0.1.3"
  "10.0.0.3/32"
];
assert removeAttrs (addresses withEarlierName) [ "aardvark" ] == addresses epsilon;
assert fleetRegistryMatches;
assert validationMatches;
assert ingressPolicyMatches;
assert headerContractMatches;
assert traefikEdgeMatches;
assert glanceListenerMatches;
pkgs.runCommandLocal "check-service-definitions" { } "touch $out"
