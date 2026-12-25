{ lib, ... }:
{
  den.aspects.gui.provides.browser.nixos = { config, ... }: {
    environment.etc."chromium/policies/managed/extra.json" =
      lib.mkIf (config.programs.chromium.enable && config.programs.chromium.extraOpts != { })
        {
          mode = lib.mkDefault "0644";
        };
  };
}
