{
  den,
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
          containerOctet = 3;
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
