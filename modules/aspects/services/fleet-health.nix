_: {
  den.aspects.nixos-services.provides.coredump-watch = {
    nixos =
      {
        options,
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

          programs.ssh.knownHosts.hermes-crash-intake = lib.mkIf cfg.enable {
            hostNames = [ config.modules.services.hostAddresses.epsilon ];
            publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINE+UZW7+eImXJ4pM8P0onKRk9hNnEcJeBCpSv+GhPRy";
          };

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
              HERMES_SSH_IDENTITY = "/home/repparw/.ssh/id_ed25519";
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
            gnused
            (servicesLib.mkDiscordNotify config.modules.services.discordChannelId)
          ];
          text = ''
            # The catalogues are plain text names that get sorted, diffed and
            # re-read, so the collation must be pinned here instead of being
            # inherited from the unit. systemd hands services the host locale
            # (alpha: LANG=en_IE.UTF-8, LC_MONETARY=es_AR.UTF-8, no LC_ALL), and
            # comm validates its inputs against LC_COLLATE: a snapshot recorded
            # in C order then reads as "not in sorted order" (en_IE orders
            # nemotron-3.5-... before nemotron-3-...), comm exits 1 and, with
            # pipefail + errexit, so does the whole service -- every run, with
            # the snapshot never moving. LC_ALL is not part of the locale
            # environment, so this has to be set by the script itself.
            export LC_ALL=C

            state_dir="''${STATE_DIRECTORY:-/var/lib/free-model-watch}"
            mkdir -p "$state_dir"

            # T3 refreshes the catalog independently of the provider health timestamp.
            # Read the user-owned cache with the user's permissions.
            cache="''${T3_OPENCODE_CACHE:-/home/repparw/.t3/caches/opencode.json}"
            opencode_gid=$(id -g repparw)
            if ! current=$(timeout 20 setpriv --reuid=repparw --regid="$opencode_gid" --init-groups -- \
              jq -ser '
                select(length == 1) | .[0]
                | select(
                    .instanceId == "opencode"
                    and .status == "ready"
                    and .enabled == true
                    and (.modelsIncomplete | not)
                    and (.modelsRetained | not)
                  )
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

            lines() {
              if [ -n "$1" ]; then
                printf '%s\n' "$1"
              fi
            }

            state_file="$state_dir/instance-free.list"
            tmp_state=""
            trap 'if [ -n "$tmp_state" ]; then rm -f "$tmp_state"; fi' EXIT

            write_snapshot() {
              tmp_state=$(mktemp "$state_dir/.instance-free.XXXXXX")
              lines "$1" > "$tmp_state"
              mv "$tmp_state" "$state_file"
              tmp_state=""
            }

            compact() {
              sed -n '1,8p' | tr '\n' ' ' |
                sed 's/[[:space:]]*$//; s/[[:space:]]\{1,\}/, /g' | cut -c 1-400
            }

            if [ ! -f "$state_file" ]; then
              write_snapshot "$current"
              echo "free-model-watch: instance-free baseline recorded ($(wc -l < "$state_file") models)"
              exit 0
            fi

            previous=$(sed '/^[[:space:]]*$/d' "$state_file" | sort -u)
            added=$(comm -13 <(lines "$previous") <(lines "$current"))
            removed=$(comm -23 <(lines "$previous") <(lines "$current"))
            if [ -z "$added" ] && [ -z "$removed" ]; then
              echo "free-model-watch: no free-model catalog change"
              exit 0
            fi

            summary="• instance-free:"
            if [ -n "$added" ]; then
              summary="$summary new: $(printf '%s\n' "$added" | compact)"
            fi
            if [ -n "$removed" ]; then
              if [ -n "$added" ]; then
                summary="$summary;"
              fi
              summary="$summary gone: $(printf '%s\n' "$removed" | compact)"
            fi

            if [ -f "$state_dir/.free-models.msgid" ]; then
              previous_mid=$(cat "$state_dir/.free-models.msgid")
              if discord-notify delete "$previous_mid"; then
                rm -f "$state_dir/.free-models.msgid"
              fi
            fi

            if ! mid=$(discord-notify post ":eyes: free-model catalog changed on $HOSTNAME"$'\n'"$summary") || [ -z "$mid" ]; then
              echo "free-model-watch: announcing the catalog change failed; snapshots kept" >&2
              exit 1
            fi

            write_snapshot "$current"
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
            };
            serviceConfig = {
              Type = "oneshot";
              # Keep Discord notification privileged for /run/secrets/hermes-env.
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
