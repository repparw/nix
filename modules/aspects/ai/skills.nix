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
