{ inputs, ... }:
{
  den.aspects.ai.provides.rules = {
    homeManager =
      let
        instructions = "${inputs.personal-skills}/instructions";
        base = builtins.readFile "${instructions}/base.md";
        communication = builtins.readFile "${instructions}/communication.md";
        opencodeAndCodex = "${base}\n${communication}";
      in
      {
        programs.opencode.context = opencodeAndCodex;
        programs.codex.context = opencodeAndCodex;
        home.file.".gemini/GEMINI.md".text = base;
      };
  };
}
