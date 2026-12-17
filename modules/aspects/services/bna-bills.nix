{ den, ... }:
{
  den.aspects.nixos-services.provides.bna-bills.nixos =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.modules.bna-bills;
      bnaBills = import ./bna-bills/_package.nix { inherit pkgs; };
      mail = cfg.paperlessMail;
      process = "runuser -u bnabills -- python3 ${./bna-bills/paperless_reminders.py} ${bnaBills.source}";
      reminders = pkgs.writeShellApplication {
        name = "paperless-bill-reminders";
        runtimeInputs = [
          pkgs.python3
          pkgs.util-linux
        ];
        text = ''
          intake() {
            /run/current-system/sw/bin/nixos-container run paperless -- paperless-manage shell -v 0 -c \
              "import sys; sys.path.insert(0, '${./bna-bills}'); sys.argv = ['bank-mail', '$1', '${toString mail.afterUid}', '${toString mail.uidValidity}']; from paperless_mail_intake import main; main()"
          }
          ${
            if mail.deliver then
              ''
                intake collect |
                  ${process} --write --archive-ready --ledger /var/lib/paperless-bill-reminders/delivered.sqlite3 |
                  intake archive
              ''
            else
              ''
                intake collect | ${process}
              ''
          }
        '';
      };
      port = 3997;
    in
    {
      options.modules.bna-bills = {
        enable = lib.mkEnableOption "Banco Nación statement webhook that pushes CalDAV VTODO tasks";
        paperlessMail = lib.mkOption {
          type = lib.types.nullOr (
            lib.types.submodule {
              options = {
                afterUid = lib.mkOption {
                  type = lib.types.ints.unsigned;
                  description = "Last Gmail All Mail UID before cutover.";
                };
                uidValidity = lib.mkOption {
                  type = lib.types.ints.positive;
                  description = "UIDVALIDITY of Gmail All Mail at cutover.";
                };
                deliver = lib.mkEnableOption "CalDAV delivery and bank-mail archiving";
              };
            }
          );
          default = null;
          description = ''
            Leave null to omit the service and timer. A watermark alone enables read-only
            validation. Drain legacy forwarding before opting into delivery.
          '';
        };
        environmentFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            Runtime path of the sops-provisioned environment file with
            BNA_WEBHOOK_TOKEN, BNA_PDF_PASSWORD, and the NEXTCLOUD_* CalDAV
            credentials.
          '';
        };
      };

      config = lib.mkIf cfg.enable {
        assertions = [
          {
            assertion = cfg.environmentFile != null;
            message = "bna-bills requires an environmentFile with BNA_WEBHOOK_TOKEN, BNA_PDF_PASSWORD, and the NEXTCLOUD_* credentials; never embed them in a URL or the Nix store.";
          }
        ];

        users.users.bnabills = {
          isSystemUser = true;
          group = "bnabills";
          description = "Banco Nación statement webhook";
        };
        users.groups.bnabills = { };

        systemd.services.paperless-bill-reminders = lib.mkIf (mail != null) {
          description = "Create bill reminders after successful Paperless import";
          after = [
            "container@paperless.service"
            "network-online.target"
          ];
          serviceConfig = {
            Type = "oneshot";
            User = "bnabills";
            Group = "bnabills";
            UMask = "0077";
            # The container command needs host root. The writer runs as bnabills.
            ExecStart = "+${lib.getExe reminders}";
          }
          // lib.optionalAttrs mail.deliver {
            EnvironmentFile = cfg.environmentFile;
            StateDirectory = "paperless-bill-reminders";
            StateDirectoryMode = "0700";
          };
        };
        systemd.timers.paperless-bill-reminders = lib.mkIf (mail != null) {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "*:03/10";
            Persistent = true;
          };
        };

        systemd.services.bna-bills = {
          description = "Banco Nación statement webhook for cf-bills";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          serviceConfig = {
            Type = "simple";
            User = "bnabills";
            Group = "bnabills";
            EnvironmentFile = cfg.environmentFile;
            ExecStart = "${lib.getExe bnaBills.receiver} --port ${toString port}";
            Restart = "on-failure";
            RestartSec = "10s";
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            # Statement PDFs are decrypted in the private /tmp, which sits on
            # epsilon's tmpfs root, and are never written to /persist.
            PrivateTmp = true;
            PrivateDevices = true;
            UMask = "0077";
            CapabilityBoundingSet = "";
            LockPersonality = true;
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              "AF_UNIX"
            ];
            RestrictSUIDSGID = true;
          };
        };

        # Reuse the existing Cloudflare Tunnel's apex hostname: no new public
        # DNS record or port. Traefik routes this exact path to loopback only.
        services.traefik.dynamicConfigOptions.http.routers.bna-bills = {
          rule = "Host(`${config.modules.services.domain}`) && Path(`/hooks/bna-bills`)";
          priority = 1000;
          entryPoints = [ "tunnel" ];
          service = "bna-bills";
          tls = { };
        };
        services.traefik.dynamicConfigOptions.http.services.bna-bills.loadBalancer.servers = [
          { url = "http://127.0.0.1:${toString port}"; }
        ];
      };
    };
}
