{ den, lib, ... }:
let
  inherit (den.lib.policy) pipe;
  inherit (lib) types mkOption;
  relativePath =
    types.addCheck (types.strMatching "[^\r\n]+") (
      path:
      builtins.match "[ \t]+" path == null
      && lib.path.subpath.isValid path
      && lib.path.subpath.components path != [ ]
      && lib.path.subpath.normalise path == "./${path}"
    )
    // {
      description = "a normalized nonempty relative path without '..' components or line breaks";
    };
in
{
  den.attributes.service-registry = {
    description = "Service-owned routing, monitoring, and backup metadata";
    type = types.submodule {
      options.name = mkOption { type = types.nonEmptyStr; };
      options.definition = mkOption {
        # A bare submodule fills in its defaults even when the entire definition is missing.
        type = types.nullOr (
          types.submodule {
            options = import ./_services/service-fields.nix { inherit lib; } // {
              backupRelativePath = mkOption {
                type = types.nullOr relativePath;
                default = null;
                description = "Backup path relative to the service configuration directory.";
              };
            };
          }
        );
        default = null;
        apply =
          definition:
          if definition == null then
            throw "service registration requires a definition"
          else if definition.backup != null && definition.backupRelativePath != null then
            throw "service registration definition cannot set both backup and backupRelativePath"
          else
            definition;
      };
    };
  };

  den.policies.collect-service-registry =
    { ... }:
    [
      (pipe.from "service-registry" [
        (pipe.collectAll ({ host, ... }: true))
        pipe.withProvenance
      ])
    ];
}
