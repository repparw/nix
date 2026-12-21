{
  den,
  inputs,
  lib,
  ...
}:
{
  perSystem =
    {
      config,
      pkgs,
      system,
      ...
    }:
    {
      packages =
        den.lib.nh.denPackages { fromFlake = true; } pkgs
        // lib.optionalAttrs (system == "x86_64-linux") {
          vmAlpha = pkgs.writeShellApplication {
            name = "vm-alpha";
            text =
              let
                host = inputs.self.nixosConfigurations.alpha.config;
              in
              ''
                ${host.system.build.vm}/bin/run-${host.networking.hostName}-vm "$@"
              '';
          };
        };

      apps = lib.optionalAttrs (system == "x86_64-linux") {
        vmAlpha = {
          type = "app";
          program = "${config.packages.vmAlpha}/bin/vm-alpha";
          meta.description = "Run the alpha NixOS VM";
        };
      };
    };
}
