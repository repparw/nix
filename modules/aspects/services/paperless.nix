{ ... }:
{
  den.aspects.nixos-services.provides.paperless = {
    service-registry = {
      name = "paperless";
      definition = {
        hostname = "paper";
        port = 8000;
        auth = "one_factor";
        container = true;
        monitor = true;
        healthcheck = "/accounts/login/";
        backupRelativePath = "paper/export";
      };
    };

    nixos =
      {
        config,
        lib,
        options,
        pkgs,
        ...
      }:
      let
        cfg = config.modules.services;
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
        service = cfg.definitions.paperless;
      in
      {
        modules = lib.optionalAttrs (options ? modules.backup.exports) {
          backup.exports.paperless = {
            unit = "paperless-exporter.service";
            machine = "paperless";
          };
        };

        systemd.tmpfiles.rules = [
          "d ${cfg.configDir}/paper 0755 393531 393531 -"
          "z ${cfg.configDir}/paper 0755 393531 393531 -"
        ];

        containers.paperless = servicesLib.mkContainer {
          inherit cfg;
          privateUsers = 393216;
          extraOptions.timeoutStartSec = "10min";
          bindMounts = {
            "/var/lib/paperless" = {
              hostPath = "${cfg.configDir}/paper";
              isReadOnly = false;
            };
          };
          extraConfig = {
            networking.firewall.allowedTCPPorts = [ service.port ];
            services.resolved.enable = true;

            services.paperless = {
              enable = true;
              port = service.port;
              address = "0.0.0.0";
              exporter = {
                enable = true;
                onCalendar = null;
                settings = {
                  "no-archive" = true;
                  "no-thumbnail" = true;
                };
              };
              settings = {
                PAPERLESS_ENABLE_HTTP_REMOTE_USER = "true";
                PAPERLESS_HTTP_REMOTE_USER_HEADER_NAME = "HTTP_CF_ACCESS_AUTHENTICATED_USER_EMAIL";
                PAPERLESS_LOGOUT_REDIRECT_URL = "https://${service.hostname}.${cfg.domain}/cdn-cgi/access/logout";
                PAPERLESS_URL = "https://${service.hostname}.${cfg.domain}";
                PAPERLESS_DISABLE_REGULAR_LOGIN = "1";
              };
            };
          };
        };
      };
  };
}
