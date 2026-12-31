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
  containerOctet = mkOption {
    type = types.nullOr (types.ints.between 2 254);
    default = null;
    description = "Last IPv4 octet on the host's container bridge, or null for a native service.";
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
