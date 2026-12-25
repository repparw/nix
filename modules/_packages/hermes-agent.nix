{
  lib,
  fetchurl,
  upstream,
  extraPythonPackages ? (_: [ ]),
}:
let
  patchelfSource = fetchurl {
    url = "https://github.com/NixOS/patchelf/releases/download/0.19.2/patchelf-0.19.2.tar.bz2";
    hash = "sha256-1K2aTlxongkRnOLzCpSw6LT5jHhZASPqIWZeNMaSiAE=";
  };
  fixPmArtifact =
    artifact:
    artifact.overrideAttrs (old: {
      nativeBuildInputs = map (
        tool:
        if (tool.pname or null) == "patchelf" && (tool.version or null) == "0.15.2" then
          tool.overrideAttrs (_: {
            version = "0.19.2";
            src = patchelfSource;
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
