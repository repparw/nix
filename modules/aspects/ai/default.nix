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
      { pkgs, ... }:
      {
        home.packages = [ pkgs.agent-workspace-linux ];
      };

    provides.gui.includes = with den.aspects.ai._; [
      hermes-desktop
      dictation
      speech
    ];
  };
}
