{ den, ... }:
{
  den.aspects.service-host.includes = [ den.policies.collect-service-registry ];

  den.aspects.service-host.nixos =
    {
      config,
      lib,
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
            // lib.optionalAttrs (definition ? backupRelativePath) {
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
      domain = svc.domain;
      lanIp =
        hostLanAddresses.${svc.lanEdgeHost} or (throw "lanEdgeHost ${svc.lanEdgeHost} missing LAN address");
      vhosts = lib.filterAttrs (_: service: (service.hostname or null) != null) generatedDefinitions;
      fqdn = service: "${service.hostname}.${domain}";
      lanNames = lib.mapAttrsToList (_: fqdn) (
        lib.filterAttrs (_: service: service.lanEdge or false) vhosts
      );
    in
    {
      imports = [
        ../../_services/service-definitions.nix
        ../../_services/address-allocator.nix
      ];

      config = {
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
      };
    };

  den.aspects.media-stack = {
    includes = with den.aspects.nixos-services._; [
      arr
      jellyfin
    ];

    nixos =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        cfg = config.modules.services;
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
        localBackupCfg = cfg // {
          definitions = lib.filterAttrs (_: service: service.host == cfg.hostName) cfg.definitions;
        };
        backupMounts = servicesLib.backupMounts localBackupCfg;
      in
      {
        config = {
          networking = {
            nat = {
              enable = true;
              internalInterfaces = [ "ve-*" ];
            };
            firewall.extraInputRules = ''
              iifname "ve-*" ip daddr ${cfg.bridgePrefix}.1 tcp dport 53 accept
              iifname "ve-*" ip daddr ${cfg.bridgePrefix}.1 udp dport 53 accept
              iifname "ve-*" accept comment "trust container interfaces"
            '';
          };

          users.groups.media = {
            gid = 900;
            members = [ config.users.users.repparw.name ];
          };

          services.resolved.settings.Resolve.DNSStubListenerExtra = "0.0.0.0";

          systemd.services =
            servicesLib.containerBackupAfters localBackupCfg
            // lib.genAttrs [ "restic-backups-offsite" "restic-backups-claro" ] (_: {
              unitConfig.RequiresMountsFor = lib.attrNames backupMounts;
            });

          modules.backup.paths = lib.attrNames backupMounts;
          fileSystems = backupMounts // {
            "${cfg.mediaPortalDir}/hdd" = {
              depends = [ "/" ];
              device = cfg.dataDir;
              fsType = "none";
              options = [
                "bind"
                "nofail"
                "noauto"
                "x-systemd.automount"
                "x-systemd.idle-timeout=10min"
                "x-gvfs-notrash"
              ];
            };
            "${cfg.mediaPortalDir}/seagate" = {
              depends = [ "/" ];
              device = cfg.externalDataDir;
              fsType = "none";
              options = [
                "bind"
                "nofail"
                "noauto"
                "x-systemd.automount"
                "x-systemd.idle-timeout=10min"
                "x-gvfs-notrash"
              ];
            };
          };

          systemd.tmpfiles.rules = [
            "d ${cfg.mediaPortalDir} 0755 root root - -"
            "d ${cfg.mediaPortalDir}/hdd 0755 root root - -"
            "d ${cfg.mediaPortalDir}/seagate 0755 root root - -"
          ];
        };
      };
  };
}
