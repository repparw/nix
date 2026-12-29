{
  lib,
  ...
}:
{
  den.aspects.gui.provides.phone = {
    user = _: {
      extraGroups = [
        "adbusers"
        "uinput"
      ];
    };

    nixos = {
      hardware.uinput.enable = true;

      networking.firewall.interfaces.eth0 = {
        allowedTCPPortRanges = [
          {
            from = 1714;
            to = 1764;
          }
        ];
        allowedUDPPortRanges = [
          {
            from = 1714;
            to = 1764;
          }
        ];
      };
    };

    homeManager =
      { config, pkgs, ... }:
      let
        kdeconnect = config.services.kdeconnect.package;
        sendClipboard = pkgs.writeShellApplication {
          name = "kdeconnect-send-clipboard";
          runtimeInputs = with pkgs; [
            coreutils
            gnugrep
            wl-clipboard
          ];
          text = ''
            set -euo pipefail

            device="$(${kdeconnect}/bin/kdeconnect-cli --list-available --id-only | head -n1)"
            if [ -z "$device" ]; then
              ${lib.getExe' pkgs.libnotify "notify-send"} \
                --urgency=critical \
                "KDE Connect" \
                "No paired phone is available"
              exit 1
            fi

            clipboard_types="$(wl-paste --list-types 2>/dev/null || true)"
            uri_mime=""
            if grep -Fqx "text/uri-list" <<< "$clipboard_types"; then
              uri_mime="text/uri-list"
            elif grep -Fqx "x-special/gnome-copied-files" <<< "$clipboard_types"; then
              uri_mime="x-special/gnome-copied-files"
            fi

            if [ -n "$uri_mime" ]; then
              sent=0
              while IFS= read -r uri; do
                uri="''${uri%$'\r'}"
                case "$uri" in
                  "" | \#* | copy | cut)
                    continue
                    ;;
                esac

                ${kdeconnect}/bin/kdeconnect-cli \
                  --device "$device" \
                  --share "$uri"
                sent=1
              done < <(wl-paste --type "$uri_mime")

              if [ "$sent" -eq 1 ]; then
                exit 0
              fi
            fi

            exec ${kdeconnect}/bin/kdeconnect-cli \
              --device "$device" \
              --send-clipboard
          '';
        };

        platformTools = pkgs.androidenv.androidPkgs.platform-tools;
        scrcpyWithPlatformTools = pkgs.scrcpy.override {
          android-tools = platformTools;
        };
      in
      {
        home.backup.paths = [ ".config/kdeconnect" ];

        home.packages = [
          sendClipboard
          scrcpyWithPlatformTools
          platformTools
        ];

        systemd.user.services.adb-server = {
          Unit.Description = "ADB server with wireless debugging discovery";
          Service = {
            Type = "simple";
            ExecStart = "${platformTools}/bin/adb server nodaemon";
            Restart = "always";
            RestartSec = 2;
          };
          Install.WantedBy = [ "default.target" ];
        };

        services.kdeconnect.enable = true;
        systemd.user.services.kdeconnect.Service = {
          ExecStart = lib.mkForce "${kdeconnect}/bin/kdeconnectd --replace";
          Restart = lib.mkForce "on-failure";
          RestartSec = 3;
        };
      };
  };
}
