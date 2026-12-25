{
  lib,
  ...
}:
{
  den.aspects.nixos-services.provides.arr = {
    service-registry = [
      {
        name = "prowlarr";
        definition = {
          hostname = "prowlarr";
          port = 9696;
          auth = "one_factor";
          container = true;
          monitor = true;
          healthcheck = "/ping";
          backupRelativePath = "prowlarr/Backups";
        };
      }
    ];

    nixos =
      { config, pkgs, ... }:
      let
        cfg = config.modules.services;
        inherit (cfg.definitions.prowlarr) port;
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
      in
      {
        containers.prowlarr = servicesLib.mkContainer {
          inherit cfg;
          privateUsers = "identity";
          serviceConfig.prowlarr = {
            enable = true;
            openFirewall = true;
            settings.server.port = port;
          };
          extraConfig = {
            users.groups.media.gid = 900;
            systemd.services.prowlarr.serviceConfig.Group = "media";
            systemd.services.prowlarr.serviceConfig.UMask = lib.mkForce "0002";
            systemd.tmpfiles.rules = [
              "d /var/lib/private/prowlarr/Backups 2775 root media -"
              "d /var/lib/private/prowlarr/Backups/scheduled 2775 root media -"
              "d /var/lib/private/prowlarr/Backups/manual 2775 root media -"
            ];
          };
          forwardPorts = [
            {
              protocol = "tcp";
              hostPort = port;
              containerPort = port;
            }
          ];
          bindMounts = {
            "/var/lib/private/prowlarr/Backups" = {
              hostPath = "${cfg.configDir}/prowlarr/Backups";
              isReadOnly = false;
            };
          };
        };
      };
  };
}
