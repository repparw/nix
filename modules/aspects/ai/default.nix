{
  den,
  ...
}:
{
  den.aspects.ai = {
    includes = with den.aspects.ai._; [
      mcp
      rules
      skills
      t3code
    ];

    provides.gui.homeManager =
      { pkgs, lib, ... }:
      {
        home.packages = lib.optional pkgs.stdenv.hostPlatform.isx86_64 pkgs.agent-workspace-linux;
      };

    provides.gui.includes = with den.aspects.ai._; [
      hermes-desktop
      dictation
      speech
    ];
  };
}
