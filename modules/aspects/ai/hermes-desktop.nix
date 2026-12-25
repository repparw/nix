{ inputs, ... }:
{
  den.aspects.ai.provides.hermes-desktop.homeManager =
    {
      lib,
      pkgs,
      ...
    }:
    let
      agent = pkgs.callPackage ../../_packages/hermes-agent.nix {
        upstream = inputs.hermes-agent.packages.${pkgs.stdenv.hostPlatform.system}.minimal;
      };
      package = agent.hermesDesktop.override {
        extraEnv = {
          HERMES_DESKTOP_HERMES = "";
          HERMES_DESKTOP_IGNORE_EXISTING = "1";
        };
      };
    in
    {
      options.modules.hermes-desktop.package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        description = "Wrapped Hermes Desktop package installed for this user";
      };

      config = {
        modules.hermes-desktop.package = package;
        home.packages = [ package ];
      };
    };
}
