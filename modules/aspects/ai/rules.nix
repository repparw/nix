{ inputs, ... }:
{
  den.aspects.ai.provides.rules = {
    homeManager =
      { config, lib, ... }:
      let
        instructions = "${inputs.personal-skills}/instructions";
        base =
          builtins.readFile "${instructions}/base.md"
          + lib.optionalString (config.programs.mcp.servers ? agent-workspace) ''

            For new graphical tasks, prefer agent-workspace with the KWin backend
            (`--session kwin`). Verify the target window is inside the workspace
            before sending input. Leave the user's desktop alone unless asked to
            control it. Stop only workspaces you created when finished.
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
