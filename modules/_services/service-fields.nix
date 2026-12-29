{ lib }:
let
  inherit (lib) types mkOption;
  backupPath =
    types.addCheck (types.strMatching "/[^\r\n]+") (
      path: builtins.match "/[ \t]*" path == null && toString (/. + path) == path
    )
    // {
      description = "a normalized non-root absolute path without line breaks";
    };
in
{
  hostname = mkOption {
    type = types.nullOr types.str;
    default = null;
  };
  container = mkOption {
    type = types.bool;
    default = false;
    description = "Whether this service runs in an nspawn container on its host.";
  };
  port = mkOption {
    type = types.nullOr types.port;
    default = null;
  };
  auth = mkOption {
    type = types.enum [
      "bypass"
      "one_factor"
      "two_factor"
      "external"
    ];
    default = "one_factor";
  };
  backup = mkOption {
    type = types.nullOr (
      types.submodule {
        options = {
          path = mkOption { type = backupPath; };
        };
      }
    );
    default = null;
  };
  monitor = mkOption {
    type = types.bool;
    default = false;
  };
  healthcheck = mkOption {
    type = types.nullOr types.str;
    default = null;
    description = "Liveness path for Glance on the local HTTPS listener.";
  };
  monitorThroughIngress = mkOption {
    type = types.bool;
    default = false;
    description = "Have Glance probe the public route instead of the backend.";
  };
  lanEdge = mkOption {
    type = types.bool;
    default = false;
    description = "LAN clients resolve this vhost to lanEdgeHost instead of publicEdgeHost.";
  };
}
