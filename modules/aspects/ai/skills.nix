{ den, inputs, ... }:
{
  flake-file.inputs.personal-skills = {
    url = "github:repparw/skills";
    flake = false;
  };

  den.aspects.ai.provides.skills.homeManager =
    { config, lib, ... }:
    let
      skillsDir = "${inputs.personal-skills}/skills";
      skills = lib.filterAttrs (
        name: type: type == "directory" && builtins.pathExists "${skillsDir}/${name}/SKILL.md"
      ) (builtins.readDir skillsDir);
    in
    {
      home.backup.paths = [
        ".config/codex/config.toml"
        ".config/codex/skills"
        ".config/codex/plugins"
        ".config/codex/goals_1.sqlite"
        ".config/codex/goals_1.sqlite-wal"
        ".config/codex/goals_1.sqlite-journal"
      ];

      programs.codex = {
        enable = true;
        package = null;
        mutableSettings = true;
        settings.apps."connector_76869538009648d5b282a4bb21c3d157".enabled = false;
      };

      home.file =
        lib.mapAttrs' (
          name: _: lib.nameValuePair ".agents/skills/${name}" { source = "${skillsDir}/${name}"; }
        ) skills
        // {
          ".gemini/config/skills".source =
            config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.agents/skills";
        };
    };
}
