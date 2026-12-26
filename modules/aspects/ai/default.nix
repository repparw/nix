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

    provides.gui.includes = with den.aspects.ai._; [
      agent-workspace
      hermes-desktop
      dictation
      speech
    ];
  };
}
