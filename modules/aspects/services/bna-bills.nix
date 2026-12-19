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
      mail = cfg.paperlessMail;
      process = "runuser -u bnabills -- python3 ${./bna-bills}/paperless_reminders.py";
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
    in
    {
      options.modules.bna-bills = {
        enable = lib.mkEnableOption "Paperless bill reminders";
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
            validation. Opt into delivery only after shadow validation; legacy forwarding
            may remain during the transition because reminder UIDs are deterministic and
            Paperless delivery is create-only.
          '';
        };
        environmentFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            Runtime path of the sops-provisioned environment file with the
            NEXTCLOUD_* CalDAV credentials.
          '';
        };
      };

      config = lib.mkIf cfg.enable {
        assertions = [
          {
            assertion = cfg.environmentFile != null;
            message = "bna-bills requires an environmentFile with the NEXTCLOUD_* CalDAV credentials; never embed them in a URL or the Nix store.";
          }
        ];

        users.users.bnabills = {
          isSystemUser = true;
          group = "bnabills";
          description = "Bill reminders";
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
      };
    };
}
