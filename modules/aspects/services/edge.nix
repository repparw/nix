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
        name = "authelia";
        definition = {
          hostname = "auth";
          port = 9091;
          auth = "bypass";
          container = true;
          monitor = true;
          healthcheck = "/api/health";
          backupRelativePath = "authelia";
        };
      }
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
          ../../_services/authelia.nix
          ../../_services/glance.nix
        ];
      };
  };
}
