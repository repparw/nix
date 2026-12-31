{ den, ... }:
{
  den.aspects.service-host.includes = [ den.policies.collect-service-registry ];

  den.aspects.service-host.nixos =
    {
      config,
      lib,
      options,
      pkgs,
      service-registry,
      ...
    }:
    let
      entries = map (
        entry:
        let
          service = entry.value;
          definition = service.definition;
          resolvedDefinition =
            removeAttrs definition [ "backupRelativePath" ]
            // lib.optionalAttrs (definition.backupRelativePath != null) {
              backup.path = "${config.modules.services.configDir}/${definition.backupRelativePath}";
            };
        in
        {
          inherit (service) name;
          value = resolvedDefinition // {
            host = entry.source.host.name;
          };
        }
      ) service-registry;
      names = map (entry: entry.name) entries;
      generatedDefinitions =
        if builtins.length names != builtins.length (lib.unique names) then
          throw "duplicate service registry entries: ${lib.concatStringsSep ", " names}"
        else
          builtins.listToAttrs entries;
      definitions = lib.mapAttrs (_: lib.mkDefault) generatedDefinitions;

      # Include hosts without service registrations in the fleet inventory.
      hostMeta = lib.concatMapAttrs (_system: hosts: hosts) den.hosts;
      hostAddresses = lib.mapAttrs (
        name: host:
        host.serviceAddress or (throw "service host ${name} is missing serviceAddress topology metadata")
      ) hostMeta;
      hostLanAddresses = lib.mapAttrs (_: host: host.lanAddress) (
        lib.filterAttrs (_: host: host ? lanAddress) hostMeta
      );
      svc = config.modules.services;
      inherit (import ../../_services/lib.nix { inherit lib pkgs; }) validContainerAddresses;
      localContainers = lib.filterAttrs (_: s: s.host == svc.hostName && s.container) svc.definitions;
      configDir = toString svc.configDir;
      localExternalBackupPaths = lib.filter (path: !(lib.hasPrefix "${configDir}/" path)) (
        lib.mapAttrsToList (_: service: service.backup.path) (
          lib.filterAttrs (_: service: service.host == svc.hostName && service.backup != null) svc.definitions
        )
      );
      domain = svc.domain;
      lanIp =
        hostLanAddresses.${svc.lanEdgeHost} or (throw "lanEdgeHost ${svc.lanEdgeHost} missing LAN address");
      vhosts = lib.filterAttrs (_: service: service.hostname != null) generatedDefinitions;
      fqdn = service: "${service.hostname}.${domain}";
      lanNames = lib.mapAttrsToList (_: fqdn) (lib.filterAttrs (_: service: service.lanEdge) vhosts);
    in
    {
      imports = [
        ../../_services/service-definitions.nix
        ../../_services/backend-firewall.nix
      ];

      config = lib.mkMerge [
        {
          assertions = [
            {
              assertion = lib.attrNames localContainers == lib.attrNames config.containers;
              message = "Container names on ${svc.hostName} must match the local service registry.";
            }
            {
              assertion = validContainerAddresses svc.bridgePrefix config.containers;
              message = "Containers on ${svc.hostName} need unique IPv4 addresses in ${svc.bridgePrefix}.2–254.";
            }
          ];

          systemd.services.systemd-machined = {
            overrideStrategy = "asDropin";
            requires = [ "systemd-machined.socket" ];
            after = [ "systemd-machined.socket" ];
          };

          modules.services = {
            inherit definitions hostAddresses hostLanAddresses;
          };

          networking.hosts = lib.mkIf (config.networking.hostName != svc.publicEdgeHost) {
            ${lanIp} = lanNames;
          };
        }
        (lib.optionalAttrs (options ? modules.backup.paths) {
          modules.backup.paths =
            lib.optional config.modules.backup.liveHome configDir ++ localExternalBackupPaths;
        })
      ];
    };

  den.aspects.media-stack = {
    includes = [ den.aspects.nixos-services._.jellyfin ];

    nixos =
      { config, lib, ... }:
      let
        cfg = config.modules.services;
        portalMounts = {
          hdd = cfg.dataDir;
          seagate = cfg.externalDataDir;
        };
      in
      {
        config = {
          networking = {
            nat = {
              enable = true;
              internalInterfaces = [ "ve-*" ];
            };
            firewall.extraInputRules = ''
              iifname "ve-*" accept comment "trust container interfaces"
            '';
          };

          users.groups.media = {
            gid = 900;
            members = [ config.users.users.repparw.name ];
          };

          services.resolved.settings.Resolve.DNSStubListenerExtra = "0.0.0.0";

          fileSystems = lib.mapAttrs' (
            name: device:
            lib.nameValuePair "${cfg.mediaPortalDir}/${name}" {
              depends = [ "/" ];
              inherit device;
              fsType = "none";
              options = [
                "bind"
                "nofail"
                "noauto"
                "x-systemd.automount"
                "x-systemd.idle-timeout=10min"
                "x-gvfs-notrash"
              ];
            }
          ) portalMounts;

          systemd.tmpfiles.rules = [
            "d ${cfg.mediaPortalDir} 0755 root root - -"
          ]
          ++ lib.mapAttrsToList (name: _: "d ${cfg.mediaPortalDir}/${name} 0755 root root - -") portalMounts;
        };
      };
  };
}
