_: {
  den.aspects.nixos-services.provides.coredump-watch = {
    nixos =
      {
        config,
        pkgs,
        lib,
        ...
      }:
      let
        cfg = config.modules.coredump-watch;

        coredumpsScript = pkgs.writeShellApplication {
          name = "coredump-watch";
          runtimeInputs = [
            pkgs.python3
            pkgs.openssh
            pkgs.systemd
          ];
          text = ''
            exec python3 ${./coredump-watch/collector.py}
          '';
        };
      in
      {
        options.modules.coredump-watch = {
          enable = lib.mkEnableOption "coredump triage through Hermes (requires a persistent journal)";

          mute = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Executable basenames whose crashes are logged locally but never notified (known-noisy crashers)";
          };

          script = lib.mkOption {
            type = lib.types.package;
            readOnly = true;
            description = "coredump-watch package";
          };
        };

        config = {
          modules.coredump-watch.script = coredumpsScript;

          systemd.services.fleet-health-coredumps = lib.mkIf cfg.enable {
            description = "Queue new coredumps for Hermes investigation";
            after = [
              "network-online.target"
              "multi-user.target"
            ];
            wants = [ "network-online.target" ];
            environment = {
              HOSTNAME = config.networking.hostName;
              MUTE_JSON = builtins.toJSON cfg.mute;
              HERMES_TARGET = "root@${config.modules.services.hostAddresses.epsilon}";
              HERMES_SSH_IDENTITY = "/home/repparw/.ssh/id_mldsa44_ed25519";
            };
            serviceConfig = {
              Type = "oneshot";
              ExecStart = lib.getExe coredumpsScript;
              StateDirectory = "fleet-health";
            };
          };

          systemd.timers.fleet-health-coredumps = lib.mkIf cfg.enable {
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnCalendar = "*:0/15";
              Persistent = true;
            };
          };
        };
      };
  };

  den.aspects.nixos-services.provides.free-model-watch = {
    nixos =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
        cfg = config.modules.free-model-watch;

        freeModelWatch = pkgs.writeShellApplication {
          name = "free-model-watch";
          runtimeInputs = with pkgs; [
            jq
            coreutils
            util-linux
            gnugrep
            gnused
            (servicesLib.mkDiscordNotify config.modules.services.discordChannelId)
          ];
          text = ''
            export LC_ALL=C

            state_dir="''${STATE_DIRECTORY:-/var/lib/free-model-watch}"
            mkdir -p "$state_dir"

            cache="''${T3_OPENCODE_CACHE:-/home/repparw/.t3/caches/opencode.json}"
            opencode_gid=$(id -g repparw)
            if ! current=$(timeout 20 setpriv --reuid=repparw --regid="$opencode_gid" --init-groups -- \
              jq -ser '
                select(length == 1) | .[0]
                | select(.instanceId == "opencode" and .status == "ready" and .enabled == true)
                | .models
                | select(type == "array" and length > 0)
                | map(.slug)
                | select(all(.[]; type == "string" and test("^[^/[:space:]]+/[^[:space:]]+\\z")))
                | map(select(sub("^[^/]+/"; "") | contains("free")))
                | unique | join("\n")
              ' "$cache"); then
              echo "free-model-watch: T3 OpenCode cache unavailable or not ready; keeping the previous snapshot" >&2
              exit 0
            fi

            compact() {
              sed '/^[[:space:]]*$/d' | sed -n '1,8p' | tr '\n' ' ' |
                sed 's/[[:space:]]*$//; s/[[:space:]]\{1,\}/, /g' | cut -c 1-400
            }

            parts=""
            changed=0

            stage=$(mktemp -d "$state_dir/.stage.XXXXXX")
            trap 'rm -rf "$stage"' EXIT

            record_source() {
              local name="$1" current="$2"
              local state_file previous added removed part
              state_file="$state_dir/$name.list"
              if [ ! -f "$state_file" ]; then
                printf '%s\n' "$current" | sed '/^[[:space:]]*$/d' > "$state_file"
                echo "free-model-watch: $name baseline recorded ($(printf '%s\n' "$current" | grep -c .) models)"
                return 0
              fi
              previous=$(sed '/^[[:space:]]*$/d' "$state_file" | LC_ALL=C sort -u)
              added=$(LC_ALL=C comm -13 <(printf '%s\n' "$previous") <(printf '%s\n' "$current") | sed '/^[[:space:]]*$/d')
              removed=$(LC_ALL=C comm -23 <(printf '%s\n' "$previous") <(printf '%s\n' "$current") | sed '/^[[:space:]]*$/d')
              if [ -z "$added" ] && [ -z "$removed" ]; then
                echo "free-model-watch: $name unchanged"
                return 0
              fi
              printf '%s\n' "$current" | sed '/^[[:space:]]*$/d' > "$stage/$name.list"
              part="• $name:"
              if [ -n "$added" ]; then
                part="$part new: $(printf '%s\n' "$added" | compact)"
              fi
              if [ -n "$removed" ]; then
                if [ -n "$added" ]; then
                  part="$part;"
                fi
                part="$part gone: $(printf '%s\n' "$removed" | compact)"
              fi
              parts="$parts
            $part"
              changed=1
            }

            record_source "instance-free" "$current"

            if [ "$changed" = 0 ]; then
              echo "free-model-watch: no free-model catalog change"
              exit 0
            fi

            if [ -f "$state_dir/.free-models.msgid" ]; then
              previous_mid=$(cat "$state_dir/.free-models.msgid")
              if discord-notify delete "$previous_mid"; then
                rm -f "$state_dir/.free-models.msgid"
              fi
            fi

            if ! mid=$(discord-notify post ":eyes: free-model catalog changed on $HOSTNAME$parts") || [ -z "$mid" ]; then
              echo "free-model-watch: announcing the catalog change failed; snapshots kept" >&2
              exit 1
            fi

            for staged in "$stage"/*.list; do
              [ -f "$staged" ] || continue
              mv "$staged" "$state_dir/"
            done
            printf '%s\n' "$mid" > "$state_dir/.free-models.msgid"
            echo "free-model-watch: catalog change posted ($mid)"

            exit 0
          '';
        };
      in
      {
        options.modules.free-model-watch = {
          enable = lib.mkEnableOption "Discord notification when the OpenCode instance's free-model catalog changes";

          interval = lib.mkOption {
            type = lib.types.str;
            default = "*-*-* 00/2:17:00";
            description = "systemd OnCalendar for the free-model-watch timer";
          };

          script = lib.mkOption {
            type = lib.types.package;
            readOnly = true;
            description = "free-model-watch package";
          };
        };

        config = {
          modules.free-model-watch.script = freeModelWatch;

          systemd.services.free-model-watch = lib.mkIf cfg.enable {
            description = "Notify Discord when free-tier model catalogs change";
            after = [ "network-online.target" ];
            wants = [ "network-online.target" ];
            environment = {
              HOSTNAME = config.networking.hostName;
              DISCORD_CHANNEL_ID = config.modules.services.discordChannelId;
            };
            serviceConfig = {
              Type = "oneshot";
              NoNewPrivileges = true;
              ExecStart = lib.getExe freeModelWatch;
              StateDirectory = "free-model-watch";
            };
          };

          systemd.timers.free-model-watch = lib.mkIf cfg.enable {
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnCalendar = cfg.interval;
              Persistent = true;
            };
          };
        };
      };
  };
}
