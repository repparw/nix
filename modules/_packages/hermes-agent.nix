{
  lib,
  upstream,
  extraPythonPackages ? (_: [ ]),
}:
let
  # NousResearch/hermes-agent#152542: patchelf 0.19.3 already includes
  # NixOS/patchelf#672. Drop only Hermes' duplicate backport.
  fixPmArtifact =
    artifact:
    artifact.overrideAttrs (old: {
      nativeBuildInputs = map (
        tool:
        if (tool.pname or null) == "patchelf" && lib.versionAtLeast tool.version "0.19.3" then
          tool.overrideAttrs (attrs: {
            patches = builtins.filter (
              patch: (patch.name or null) != "patchelf-fix-executable-header-load-overlap.patch"
            ) (attrs.patches or [ ]);
          })
        else
          tool
      ) (old.nativeBuildInputs or [ ]);
    });
in
upstream.override (previous: {
  extraPythonPackages = extraPythonPackages upstream.passthru.python.pkgs;
  pmPackages = lib.mapAttrs (_: fixPmArtifact) previous.pmPackages;
})
