{
  den,
  lib,
  ...
}:
{
  den.aspects.nixos-services.provides.edge = {
    includes = [
      den.aspects.edge-tunnel
      den.aspects.nixos-services._.miniflux
    ];
    service-registry = [
      {
        name = "glance";
        definition = {
          port = 8080;
          auth = "bypass";
          container = true;
        };
      }
    ];

    nixos =
      { ... }:
      {
        imports = [
          ../../_services/proxy.nix
          ../../_services/glance.nix
        ];
      };
  };
}
