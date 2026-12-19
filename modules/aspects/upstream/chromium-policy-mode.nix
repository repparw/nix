{ den, lib, ... }:
{
  # NixOS/nixpkgs#581819: store symlinks keep epoch mtimes, so Chromium
  # can accept an empty policy while activation replaces the directory.
  den.aspects.gui.provides.browser.nixos = { config, ... }: {
    environment.etc."chromium/policies/managed/extra.json" =
      lib.mkIf (config.programs.chromium.enable && config.programs.chromium.extraOpts != { })
        {
          mode = lib.mkDefault "0644";
        };
  };
}
