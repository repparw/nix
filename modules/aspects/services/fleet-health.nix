{
  lib,
  pkgs,
  ...
}:
let
  mkDiscordNotify = (import ../../_services/lib.nix { inherit lib pkgs; }).mkDiscordNotify;
in
{
  den.aspects.nixos-services.provides.fleet-health = {
    nixos =
      {
        config,
        pkgs,
        ...
      }:
      let
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
        cfg = config.modules.services;
        # Align strict local readiness with the monitoring agent's inventory.
        localUnits =
          map (name: "container@${name}") (
            lib.attrNames (lib.filterAttrs (_: container: container.autoStart) config.containers)
          )
          ++ lib.optional config.services.traefik.enable "traefik";
        remoteHosts = lib.filter (host: host != cfg.hostName) (lib.attrNames cfg.hostAddresses);
        vhostProbes = lib.concatStringsSep "\n" (
          map
            (
              name:
              let
                service = cfg.definitions.${name};
                fqdn = "${service.hostname}.${cfg.domain}";
              in
              if service.probePublicRoute then
                ''
                  http ${lib.escapeShellArg name} ${lib.escapeShellArg (servicesLib.serviceUrl cfg config name)} ""
                  # The registry requests backend and public-route checks.
                  remote ${lib.escapeShellArg cfg.publicEdgeHost} ${lib.escapeShellArg service.hostname} https://${fqdn}/ 200''
              else if service.healthcheck != null then
                "            remote \"${service.host} ${cfg.publicEdgeHost}\" ${name} ${
                              servicesLib.publicHealthUrl cfg config name
                            } 200"
              else if service.container && service.host != cfg.hostName then
                "container_http ${
                  lib.escapeShellArg cfg.hostAddresses.${service.host}
                } ${lib.escapeShellArg name} ${toString service.port} ${lib.escapeShellArg fqdn}"
              else
                "host_http ${
                  lib.escapeShellArg cfg.hostAddresses.${service.host}
                } ${lib.escapeShellArg name} ${toString service.port} ${lib.escapeShellArg fqdn}"
            )
            (
              lib.sort (a: b: a < b) (
                lib.attrNames (lib.filterAttrs (_: service: (service.hostname or null) != null) cfg.definitions)
              )
            )
        );
        probeScript = pkgs.writeShellApplication {
          name = "fleet-health-probe";
          runtimeInputs = with pkgs; [
            curl
            coreutils
            systemd
            openssh
            config.modules.fleet-unit-state.snapshot
          ];
          text = ''
            strict=0
            local_only=0
            for arg in "$@"; do
              case "$arg" in
                --strict) strict=1 ;;
                --local) local_only=1 ;;
                *) echo "usage: fleet-health-probe [--strict] [--local]" >&2; exit 2 ;;
              esac
            done

            failures=0
            fail() {
              echo "$1: $2" >&2
              failures=$((failures + 1))
            }

            for unit in ${lib.escapeShellArgs localUnits}; do
              if ! systemctl is-active --quiet "$unit"; then
                fail "$unit" "systemd inactive"
              fi
            done
            if [ "$(systemctl is-failed restic-backups-offsite)" = failed ]; then
              fail restic-backups-offsite "oneshot failed"
            fi

            check_units() {
              local host="$1" address="$2" current
              if [ "$host" = "${config.networking.hostName}" ]; then
                if ! current=$(fleet-unit-snapshot); then
                  fail "$host" "failed-unit snapshot unavailable"
                  return
                fi
              elif ! current=$(timeout 30 ssh \
                -i /home/repparw/.ssh/id_ed25519 \
                -o BatchMode=yes -o IdentitiesOnly=yes \
                -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
                "root@$address" fleet-unit-snapshot); then
                fail "$host" "failed-unit snapshot unavailable"
                return
              fi
              if [ -n "$current" ]; then
                fail "$host" "$current"
              fi
            }

            if [ "$strict" != 1 ]; then
              check_units ${lib.escapeShellArg config.networking.hostName} ""
              if [ "$local_only" != 1 ]; then
                ${lib.concatMapStringsSep "\n" (
                  host: "check_units ${lib.escapeShellArg host} ${lib.escapeShellArg cfg.hostAddresses.${host}}"
                ) remoteHosts}
              fi
            fi

            http() {
              local name="$1" url="$2" want="$3" code
              shift 3
              code=$(curl -s -m 6 -o /dev/null -w '%{http_code}' "$@" "$url" || true)
              if [ -n "$want" ]; then
                if [ "$code" != "$want" ]; then fail "$name" "got $code want $want"; fi
              elif [ "$code" = 000 ]; then
                fail "$name" "no response"
              fi
            }
            remote() {
              local name="$2"
              shift 2
              [ "$local_only" = 1 ] && return 0
              http "$name" "$@"
            }
            container_http() {
              local address="$1" name="$2" port="$3" fqdn="$4" code
              [ "$local_only" = 1 ] && return 0
              if ! code=$(timeout 20 ssh \
                -i /home/repparw/.ssh/id_ed25519 \
                -o BatchMode=yes -o IdentitiesOnly=yes \
                -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
                "root@$address" bash -s -- "$name" "$port" "$fqdn" <<'PROBE'
            set -eu
            address=$(nixos-container show-ip "$1")
            curl -s --max-time 6 -o /dev/null -w '%{http_code}' -H "Host: $3" "http://$address:$2/"
            PROBE
              ); then
                fail "$name" "private backend probe failed"
                return 0
              fi
              case "$code" in
                200 | 301 | 302 | 303 | 307 | 308 | 401 | 403) ;;
                *) fail "$name" "private backend returned $code" ;;
              esac
            }
            host_http() {
              local address="$1" name="$2" port="$3" fqdn="$4" code
              [ "$local_only" = 1 ] && return 0
              if ! code=$(timeout 20 ssh \
                -i /home/repparw/.ssh/id_ed25519 \
                -o BatchMode=yes -o IdentitiesOnly=yes \
                -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
                "root@$address" bash -s -- "$name" "$port" "$fqdn" <<'PROBE'
            set -eu
            curl -s --max-time 6 -o /dev/null -w '%{http_code}' -H "Host: $3" "http://127.0.0.1:$2/"
            PROBE
              ); then
                fail "$name" "backend probe failed"
                return 0
              fi
              case "$code" in
                200 | 301 | 302 | 303 | 307 | 308 | 401 | 403) ;;
                *) fail "$name" "backend returned $code" ;;
              esac
            }
            ${vhostProbes}
            if [ "$strict" != 1 ] && [ "$local_only" != 1 ]; then
              http grafana-cloud ${config.modules.monitoring.cloudUrl}/api/health 200
            fi
            remote ${lib.escapeShellArg cfg.publicEdgeHost} apex https://${cfg.domain}/ 200
            [ "$failures" -eq 0 ]
          '';
        };
      in
      {
        options.modules.fleet-health.probe = lib.mkOption {
          type = lib.types.package;
          readOnly = true;
          description = "Read-only fleet-health-probe; --strict checks deployment readiness, --local skips cross-host probes";
        };
        config = {
          modules.fleet-health.probe = probeScript;
          environment.systemPackages = [ probeScript ];
        };
      };
  };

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
        cfg = config.modules.free-model-watch;

        freeModelWatch = pkgs.writeShellApplication {
          name = "free-model-watch";
          runtimeInputs = with pkgs; [
            jq
            coreutils
            util-linux
            gnugrep
            gnused
            (mkDiscordNotify pkgs config.modules.services.discordChannelId)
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

            opencode_bin="''${OPENCODE_BIN:-/etc/profiles/per-user/repparw/bin/opencode}"
            opencode_home="''${OPENCODE_HOME:-/home/repparw}"

            opencode_gid=$(id -g repparw)

            # The notifier needs the root-only hermes-env secret, so only the
            # OpenCode command runs as repparw. Plugins must not run as root.
            fetch_instance() {
              local payload ids previous_ids="" have_previous=0 attempt
              # Model snapshots may precede plugin activation. Confirm a
              # complete JSON response twice before accepting any changes.
              for attempt in 1 2 3; do
                payload=$(timeout 20 setpriv --reuid=repparw --regid="$opencode_gid" --init-groups -- env HOME="$opencode_home" "$opencode_bin" api get '/api/model?types=chat') || payload=
                if [ -n "$payload" ] &&
                  printf '%s\n' "$payload" | jq -e '
                    type == "object" and
                    (.data | type == "array" and length > 0) and
                    all(.data[];
                      (.providerID | type == "string" and length > 0) and
                      (.id | type == "string" and length > 0))
                  ' >/dev/null 2>&1; then
                  ids=$(printf '%s\n' "$payload" | jq -r '.data[] | select(.id | contains("free")) | .providerID + "/" + .id' |
                    LC_ALL=C sort -u) || return 1
                  if [ "$have_previous" = 1 ] && [ "$ids" = "$previous_ids" ]; then
                    printf '%s' "$ids"
                    return 0
                  fi
                  previous_ids="$ids"
                  have_previous=1
                else
                  have_previous=0
                fi
                [ "$attempt" = 3 ] || sleep "''${RETRY_SECS:-5}"
              done
              return 1
            }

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

            if current=$(fetch_instance); then
              record_source "instance-free" "$current"
            else
              echo "free-model-watch: instance-free catalog unavailable; keeping the previous snapshot" >&2
              exit 1
            fi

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
              # Keep Discord notification privileged for /run/secrets/hermes-env.
              # The OpenCode CLI and plugins run as repparw through setpriv (no PAM).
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
