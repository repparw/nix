{ den, lib, ... }:
let
  inherit (den.lib.policy) pipe;
  inherit (lib) types mkOption;
  relativePath =
    types.addCheck (types.strMatching "[^\r\n]+") (
      path: lib.path.subpath.isValid path && lib.path.subpath.components path != [ ]
    )
    // {
      description = "a nonempty relative path without '..' components or line breaks";
    };
in
{
  den.attributes.service-registry = {
    description = "Service-owned routing, monitoring, and backup metadata";
    type = types.submodule {
      options.name = mkOption { type = types.nonEmptyStr; };
      options.definition = mkOption {
        type = types.submodule {
          options = import ./_services/service-fields.nix { inherit lib; } // {
            backupRelativePath = mkOption {
              type = types.nullOr relativePath;
              default = null;
              description = "Backup path relative to the service configuration directory.";
            };
          };
        };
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
