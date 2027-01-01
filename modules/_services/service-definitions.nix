{ config, lib, ... }:
let
  inherit (lib) types mkOption;
  cfg = config.modules.services;
  serviceType = types.submodule {
    options = import ./service-fields.nix { inherit lib; } // {
      host = mkOption {
        type = types.str;
        description = "Hosting machine name. Remote backends use hostAddresses; the current host uses the container bridge or 127.0.0.1.";
      };
    };
  };
  validateDefinitions =
    hostAddresses: definitions:
    let
      hasValidHostname =
        hostname:
        hostname == null
        || (
          builtins.stringLength hostname <= 63
          && builtins.match "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$" hostname != null
        );
      invalid = lib.filterAttrs (
        _: service:
        (service.hostname != null && service.port == null)
        || (service.monitor && (service.hostname == null || service.port == null))
        || (service.healthcheck != null && (service.hostname == null || service.port == null))
      ) definitions;
      invalidHostnames = lib.attrNames (
        lib.filterAttrs (_: service: !hasValidHostname service.hostname) definitions
      );
      unknownHosts = lib.attrNames (
        lib.filterAttrs (_: service: !(lib.hasAttr service.host hostAddresses)) definitions
      );
      containers = lib.filter (s: s.containerOctet != null) (lib.attrValues definitions);
      hostnames = lib.filter (hostname: hostname != null) (
        lib.catAttrs "hostname" (lib.attrValues definitions)
      );
      duplicateHostnames = lib.filter (
        hostname: builtins.length (lib.filter (candidate: candidate == hostname) hostnames) > 1
      ) (lib.unique hostnames);
    in
    if invalid != { } then
      throw "invalid service definitions: ${lib.concatStringsSep ", " (lib.attrNames invalid)}; routed, monitored, and healthcheck-bearing services require both hostname and port"
    else if invalidHostnames != [ ] then
      throw "invalid service definition hostnames: ${lib.concatStringsSep ", " invalidHostnames}; hostnames must be lowercase DNS labels"
    else if unknownHosts != [ ] then
      throw "service definitions reference hosts missing from modules.services.hostAddresses: ${lib.concatStringsSep ", " unknownHosts}"
    else if duplicateHostnames != [ ] then
      throw "duplicate service definition hostnames: ${lib.concatStringsSep ", " duplicateHostnames}"
    else if !lib.allUnique (map (s: { inherit (s) host containerOctet; }) containers) then
      throw "duplicate container octet on the same host"
    else
      definitions;
in
{
  options.modules.services = {
    dataDir = mkOption {
      type = types.path;
      default = "/mnt/hdd/media";
    };

    externalDataDir = mkOption {
      type = types.path;
      default = "/mnt/seagate";
    };

    mediaPortalDir = mkOption {
      type = types.path;
      default = "/home/containers/media";
    };

    configDir = mkOption {
      type = types.path;
      default = "/home/containers/config";
    };

    domain = mkOption {
      type = types.str;
      default = "repparw.com";
    };

    discordChannelId = mkOption {
      type = types.str;
      default = "1515064288191053979";
    };

    definitions = mkOption {
      type = types.attrsOf serviceType;
      default = { };
      apply = validateDefinitions cfg.hostAddresses;
      description = "Shared service facts used to derive reachability, routing, monitoring, and backups.";
    };

    hostAddresses = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Known hosts and their Tailscale addresses for cross-host access.";
    };

    hostLanAddresses = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "LAN addresses for hosts with a configured home uplink.";
    };

    lanEdgeHost = mkOption {
      type = types.str;
      default = "pi";
      description = "Host whose LAN address clients use for LAN edge virtual hosts.";
    };

    publicEdgeHost = mkOption {
      type = types.str;
      default = "epsilon";
      description = "Host that serves public edge virtual hosts.";
    };

    bridgePrefix = mkOption {
      type = types.str;
      default = "10.231.136";
      description = "Container bridge subnet prefix (first three octets) for this host's local containers.";
    };

    hostName = mkOption {
      type = types.str;
      default = "";
      description = "Name of the host evaluating this config (== networking.hostName).";
    };

  };

  config.modules.services.hostName = config.networking.hostName;
}
