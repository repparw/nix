{ inputs, lib, ... }:
{
  den.aspects.ai.provides.agent-workspace.homeManager =
    { pkgs, ... }:
    let
      system = pkgs.stdenv.hostPlatform.system;
    in
    {
      home.packages = lib.optional (
        system == "x86_64-linux"
      ) inputs.self.packages.${system}.agent-workspace-linux;
    };

  perSystem =
    { system, ... }:
    {
      packages = lib.optionalAttrs (system == "x86_64-linux") {
        agent-workspace-linux =
          inputs.self.nixosConfigurations.alpha.pkgs.callPackage ../../_packages/agent-workspace-linux.nix
            { };
      };
    };
}
