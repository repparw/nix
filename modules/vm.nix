{
  den,
  inputs,
  lib,
  ...
}:
{
  perSystem =
    {
      pkgs,
      system,
      ...
    }:
    let
      vm = inputs.self.nixosConfigurations.alpha.config.system.build.vm;
    in
    {
      config = lib.mkMerge [
        {
          packages = den.lib.nh.denPackages { fromFlake = true; } pkgs;
        }
        (lib.optionalAttrs (system == "x86_64-linux") {
          packages.vmAlpha = vm;
          apps.vmAlpha = {
            type = "app";
            program = lib.getExe vm;
            meta.description = "Run the alpha NixOS VM";
          };
        })
      ];
    };
}
