{ den, inputs, ... }:
{
  den.aspects.ai.provides.rules = {
    homeManager =
      let
        instructions = "${inputs.personal-skills}/instructions";
        base = builtins.readFile "${instructions}/base.md" + ''

          Resolve missing standalone tools through `,` or `nix shell`.
        '';
        communication = builtins.readFile "${instructions}/communication.md";
        opencodeAndCodex = "${base}\n${communication}";
      in
      {
        xdg.configFile."opencode/AGENTS.md".text = opencodeAndCodex;
        xdg.configFile."codex/AGENTS.md".text = opencodeAndCodex;
        home.file.".gemini/GEMINI.md".text = base;
      };
  };
}
