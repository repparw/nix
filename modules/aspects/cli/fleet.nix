{ den, lib, ... }:
let
  serviceAddresses = lib.mapAttrs (_: host: host.serviceAddress) (
    lib.concatMapAttrs (_system: hosts: hosts) den.hosts
  );
  hostNames = lib.attrNames serviceAddresses;
in
{
  den.aspects.fleet-cli.nixos =
    {
      pkgs,
      ...
    }:
    let
      healthProbeHost = "pi";
      hostAddressCases = lib.concatMapStringsSep "\n" (host: ''
        ${lib.escapeShellArg host}) printf '%s\n' ${lib.escapeShellArg serviceAddresses.${host}} ;;
      '') hostNames;
      hostWords = lib.concatMapStringsSep " " lib.escapeShellArg hostNames;

      fleet = pkgs.writeShellApplication {
        name = "fleet";
        runtimeInputs = with pkgs; [
          coreutils
          gawk
          jq
          openssh
          systemd
          util-linux
        ];
        text = ''
          controller_name=${lib.escapeShellArg healthProbeHost}

          commands_json() {
            cat <<'EOF'
          [
            {"path":["commands"],"description":"List the fleet command surface","scope":"local","usage":"fleet commands [--json]"},
            {"path":["health"],"description":"Show read-only fleet health from existing per-host monitoring facts","scope":"fleet","usage":"fleet health [--json] [--local]"},
            {"path":["health","probe"],"description":"Run the existing fleet health probe on the controller","scope":"controller","usage":"fleet health probe [--strict] [--local]"},
            {"path":["debug"],"description":"Collect a concise diagnostic bundle locally or from a named host","scope":"host","usage":"fleet debug [host]"}
          ]
          EOF
          }

          root_help() {
            printf 'Usage: fleet <command> [arguments]\n\nCommands:\n'
            commands_json | jq -r '.[] | "  \(.usage)\n      \(.description)"'
            printf '\nMachine-readable discovery:\n  fleet commands --json\n'
          }

          cmd_help() {
            commands_json | jq -r --arg key "$*" '
              .[] | select((.path | join(" ")) == $key) | "Usage: \(.usage)\n\n\(.description)\nScope: \(.scope)"'
          }

          host_address() {
            case "$1" in
          ${hostAddressCases}
              *) return 1 ;;
            esac
          }

          ssh_host() {
            local host="$1"
            shift
            local address
            address=$(host_address "$host") || {
              echo "unknown fleet host: $host" >&2
              return 2
            }
            ssh \
              -o BatchMode=yes \
              -o StrictHostKeyChecking=accept-new \
              -o ConnectTimeout=10 \
              "root@$address" "$@"
          }

          health_eval_host() {
            local host="$1" source="$2" now="$3" reachable="$4" error="$5"
            jq -Rn --arg host "$host" --arg source "$source" --argjson now "$now" \
              --argjson reachable "$reachable" --arg error "$error" '
              def fmt_dur: if . == null then "unknown" else ([0, floor] | max) as $s |
                if $s < 120 then "\($s)s" elif $s < 7200 then "\($s / 60 | floor)m"
                elif $s < 172800 then "\($s / 3600 | floor)h" else "\($s / 86400 | floor)d" end end;
              def unknown($msg): {
                host: $host, status: "unknown", reachable: $reachable, source: $source,
                collected_at: null, age_seconds: null, stale: null, failed_units: null,
                required_services: null, reboot_required: null,
                backup: {status: "unknown", last_success_at: null, age_seconds: null, incomplete_exports: null},
                issues: [$msg]
              };
              if ($reachable | not) or $error != "" then
                unknown(if $error != "" then $error else "unknown error" end)
              else
                reduce (inputs | gsub("^\\s+|\\s+$"; "") | select(. != "" and (startswith("#") | not))) as $line (
                  {err: null, collected_at: null, failed_count: null, reboot_raw: null, backup_last_success: null,
                   failed_units: [], req_active: [], req_inactive: [], incomplete_exports: []};
                  if .err != null then .
                  else
                    ([$line | capture("^(?<name>[a-zA-Z_:][a-zA-Z0-9_:]*)(?:\\{(?<raw_labels>[^}]*)\\})?\\s+(?<val>[+-]?(?:[0-9]+(?:\\.[0-9]*)?|\\.[0-9]+)(?:[eE][+-]?[0-9]+)?)$")] | .[0]) as $m |
                    if $m == null then .err = "malformed metric line: \($line)"
                    elif ($m.raw_labels != null and ($m.raw_labels | test("^([a-zA-Z_][a-zA-Z0-9_]*=\"(?:\\\\.|[^\"\\\\])*\"(,[a-zA-Z_][a-zA-Z0-9_]*=\"(?:\\\\.|[^\"\\\\])*\")*)?$") | not)) then
                      .err = "malformed metric labels: \($line)"
                    else
                      (if ($m.raw_labels // "") == "" then {}
                       else [$m.raw_labels | scan("([a-zA-Z_][a-zA-Z0-9_]*)=(\"(?:\\\\.|[^\"\\\\])*\")") | {key: .[0], value: (.[1] | fromjson)}] | from_entries end) as $labels |
                      ($m.val | tonumber) as $v |
                      if $m.name == "fleet_health_collection_timestamp_seconds" and (($labels.collector // "host") == "host") then .collected_at = ($v | floor)
                      elif $m.name == "fleet_failed_units" then .failed_count = ($v | floor)
                      elif $m.name == "fleet_failed_unit" and $v == 1 and ($labels.name // "") != "" then .failed_units += [$labels.name]
                      elif $m.name == "fleet_required_unit_active" and ($labels.name // "") != "" then
                        if $v == 1 then .req_active += [$labels.name] else .req_inactive += [$labels.name] end
                      elif $m.name == "fleet_reboot_required" then .reboot_raw = ($v | floor)
                      elif $m.name == "fleet_backup_last_success_timestamp_seconds" then .backup_last_success = ($v | floor)
                      elif $m.name == "fleet_backup_export_complete" and $v != 1 and ($labels.export // "") != "" then .incomplete_exports += [$labels.export]
                      else . end
                    end
                  end
                ) |
                if .err != null then unknown(.err)
                elif .collected_at == null or .failed_count == null or .reboot_raw == null or .backup_last_success == null then
                  unknown("incomplete monitoring facts")
                else
                  (.failed_units | sort) as $fu | (.req_active | sort) as $ra |
                  (.req_inactive | sort) as $ri | (.incomplete_exports | sort) as $ie |
                  ($now - .collected_at) as $age | ($age > 300 or $age < -60) as $stale |
                  (if .backup_last_success > 0 then .backup_last_success else null end) as $last_ok |
                  (if $last_ok != null then ($now - $last_ok) else null end) as $b_age |
                  (if (($fu | index("restic-backups-offsite.service")) != null) or ($ie | length > 0) then "failed"
                   elif $last_ok == null then "unknown"
                   elif $b_age > 129600 then "stale"
                   else "healthy" end) as $b_status |
                  ((if $stale then ["stale metrics (age \($age | fmt_dur))"] else [] end) +
                   (if ($fu | length) > 0 then ["failed units: \($fu | join(", "))"]
                    elif .failed_count > 0 then ["failed units: \(.failed_count)"] else [] end) +
                   (if ($ri | length) > 0 then ["inactive required services: \($ri | join(", "))"] else [] end) +
                   (if $b_status == "failed" then
                      [if ($ie | length) > 0 then "incomplete backup exports: \($ie | join(", "))" else "backup failed" end]
                    elif $b_status == "unknown" then ["backup never succeeded"]
                    elif $b_status == "stale" then ["stale backup (age \($b_age | fmt_dur))"] else [] end)) as $issues |
                  (if $stale then "unknown"
                   elif .failed_count > 0 or ($fu | length) > 0 or ($ri | length) > 0 or $b_status == "failed" then "unhealthy"
                   elif $b_status == "unknown" or $b_status == "stale" then "unknown"
                   else "healthy" end) as $status |
                  {
                    host: $host, status: $status, reachable: true, source: $source,
                    collected_at: .collected_at, age_seconds: $age, stale: $stale,
                    failed_units: $fu, required_services: {active: $ra, inactive: $ri},
                    reboot_required: (.reboot_raw != 0),
                    backup: {status: $b_status, last_success_at: $last_ok, age_seconds: $b_age, incomplete_exports: $ie},
                    issues: $issues
                  }
                end
              end
            '
          }

          health_format_text() {
            jq -r '
              def fmt_dur: if . == null then "unknown" else ([0, floor] | max) as $s |
                if $s < 120 then "\($s)s" elif $s < 7200 then "\($s / 60 | floor)m"
                elif $s < 172800 then "\($s / 3600 | floor)h" else "\($s / 86400 | floor)d" end end;
              .hosts[] |
              if .collected_at == null then
                "\(.host)\t\(.status)\tfailed=unknown\trequired=unknown\treboot=unknown\tbackup=unknown\tdetail=\((.issues | join("; ")) | if . == "" then "unknown" else . end)"
              else
                (if (.failed_units | length) > 0 then "\(.failed_units | length)(\(.failed_units | join(",")))" else "0" end) as $failed |
                ((.required_services.active | length) as $a | (.required_services.inactive | length) as $i |
                  "\($a)/\($a + $i)" + (if $i > 0 then "(\(.required_services.inactive | join(",")))" else "" end)) as $req |
                ((if .backup.status == "healthy" then "ok" else .backup.status end) +
                  "(" + (if .backup.last_success_at != null then (.backup.age_seconds | fmt_dur) else "never" end) + ")") as $backup |
                "\(.host)\t\(.status)\tfailed=\($failed)\trequired=\($req)\treboot=\(if .reboot_required then "yes" else "no" end)\tbackup=\($backup)\tage=\(.age_seconds | fmt_dur)\(if .stale then "(stale)" else "" end)"
              end
            '
          }

          health_inspect_local() {
            local host="$1" now="$2" metrics_path="$3"
            if [ ! -e "$metrics_path" ]; then
              health_eval_host "$host" local "$now" true "metrics missing" </dev/null
            elif [ ! -r "$metrics_path" ]; then
              health_eval_host "$host" local "$now" true "metrics unreadable" </dev/null
            else
              health_eval_host "$host" local "$now" true "" <"$metrics_path"
            fi
          }

          health_inspect_peer() {
            local host="$1" now="$2" metrics_path="$3" ssh_bin="$4"
            local address out_file err_file rc detail
            address=$(host_address "$host")
            out_file=$(mktemp)
            err_file=$(mktemp)
            rc=0
            timeout 10 "$ssh_bin" \
              -o BatchMode=yes \
              -o StrictHostKeyChecking=accept-new \
              -o ConnectTimeout=5 \
              "$address" cat "$metrics_path" >"$out_file" 2>"$err_file" || rc=$?
            if [ "$rc" -eq 0 ]; then
              health_eval_host "$host" ssh "$now" true "" <"$out_file"
            else
              detail=$(tail -n 1 "$err_file" 2>/dev/null || true)
              [ -n "$detail" ] || detail=$(tail -n 1 "$out_file" 2>/dev/null || true)
              [ "$rc" -ne 124 ] || detail="ssh timed out"
              [ -n "$detail" ] || detail="exit $rc"
              case "$rc:$detail" in
                1:*"No such file or directory"*)
                  health_eval_host "$host" ssh "$now" true "metrics missing" </dev/null ;;
                1:*"Permission denied"*)
                  health_eval_host "$host" ssh "$now" true "metrics unreadable: $detail" </dev/null ;;
                *)
                  health_eval_host "$host" ssh "$now" false "unreachable: $detail" </dev/null ;;
              esac
            fi
            rm -f "$out_file" "$err_file"
          }

          cmd_health() {
            local json_output=0 local_only=0 arg
            for arg in "$@"; do
              case "$arg" in
                --json) json_output=1 ;;
                --local) local_only=1 ;;
                *) printf 'usage: fleet health [--json] [--local]\n' >&2; return 2 ;;
              esac
            done

            local local_host metrics_path now ssh_bin report tmpdir host pid
            local_host="''${FLEET_HEALTH_LOCAL_HOST:-$(hostname)}"
            metrics_path="''${FLEET_HEALTH_METRICS_PATH:-/var/lib/fleet-metrics/textfile/fleet-host.prom}"
            now="''${FLEET_HEALTH_NOW:-$(date +%s)}"
            ssh_bin="''${FLEET_HEALTH_SSH_BIN:-ssh}"

            if [ "$local_only" -eq 1 ]; then
              report=$(health_inspect_local "$local_host" "$now" "$metrics_path" | jq -s --argjson now "$now" '
                {status: .[0].status, generated_at: $now, local_only: true, hosts: .}')
            else
              tmpdir=$(mktemp -d)
              local pids=() files=()
              for host in ${hostWords}; do
                if [ "$host" = "$local_host" ]; then
                  health_inspect_local "$host" "$now" "$metrics_path" >"$tmpdir/$host.json" &
                else
                  health_inspect_peer "$host" "$now" "$metrics_path" "$ssh_bin" >"$tmpdir/$host.json" &
                fi
                pids+=("$!")
                files+=("$tmpdir/$host.json")
              done
              for pid in "''${pids[@]}"; do wait "$pid" || true; done
              report=$(jq -s --argjson now "$now" '
                {
                  status: (if length == 0 then "unknown"
                           elif any(.status == "unhealthy") then "unhealthy"
                           elif any(.status == "unknown") then "unknown"
                           else "healthy" end),
                  generated_at: $now, local_only: false, hosts: .
                }' "''${files[@]}")
              rm -rf "$tmpdir"
            fi

            if [ "$json_output" -eq 1 ]; then
              printf '%s\n' "$report"
            else
              printf '%s\n' "$report" | health_format_text
            fi
            printf '%s\n' "$report" | jq -e '.status == "healthy"' >/dev/null
          }

          debug_local() {
            local host system_state current booted profile failed unit rc reboot
            host=$(hostname)
            echo "== fleet debug: $host =="
            printf 'configuration_revision: '
            nixos-version --configuration-revision 2>/dev/null || echo unknown
            current=$(readlink -f /run/current-system 2>/dev/null || true)
            booted=$(readlink -f /run/booted-system 2>/dev/null || true)
            profile=$(readlink -f /nix/var/nix/profiles/system 2>/dev/null || true)
            printf 'current_system: %s\n' "''${current:-unknown}"
            printf 'booted_system: %s\n' "''${booted:-unknown}"
            printf 'profile_system: %s\n' "''${profile:-unknown}"
            reboot=unknown
            rc=0
            fleet-reboot-required >/dev/null 2>&1 || rc=$?
            case "$rc" in
              0) reboot=pending ;;
              1) reboot=clear ;;
            esac
            printf 'reboot_required: %s\n' "$reboot"
            system_state=$(systemctl is-system-running 2>/dev/null || true)
            printf 'system_state: %s\n' "''${system_state:-unknown}"

            echo
            echo '== failed units =='
            failed=$(systemctl --failed --no-legend --plain 2>/dev/null || true)
            if [ -n "$failed" ]; then
              printf '%s\n' "$failed"
            else
              echo none
            fi

            echo
            echo '== filesystems =='
            df -h -x tmpfs -x devtmpfs 2>&1 || true

            if [ -n "$failed" ]; then
              echo
              echo '== failed-unit journal tails =='
              printf '%s\n' "$failed" | awk '{print $1}' | while IFS= read -r unit; do
                [ -n "$unit" ] || continue
                echo "--- $unit ---"
                journalctl -u "$unit" -n 20 --no-pager 2>&1 || true
              done
            fi

            echo
            echo '== update state =='
            systemctl show nixos-upgrade.service \
              -p ActiveState -p SubState -p Result -p ExecMainStatus -p ExecMainExitTimestamp \
              --no-pager 2>&1 || true
            systemctl show nixos-upgrade.timer \
              -p ActiveState -p LastTriggerUSec -p NextElapseUSecRealtime \
              --no-pager 2>&1 || true
          }

          cmd_commands() {
            case "''${1-}" in
              "") commands_json | jq -r '.[] | "\(.usage)\t\(.description)"' ;;
              --json)
                [ "$#" -eq 1 ] || { printf 'usage: fleet commands [--json]\n' >&2; return 2; }
                commands_json
                ;;
              *) printf 'usage: fleet commands [--json]\n' >&2; return 2 ;;
            esac
          }

          cmd_health_probe() {
            if [ "$(hostname)" = "$controller_name" ]; then
              exec fleet-health-probe "$@"
            fi
            ssh_host "$controller_name" fleet-health-probe "$@"
          }

          cmd_debug() {
            [ "$#" -le 1 ] || { printf 'usage: fleet debug [host]\n' >&2; return 2; }
            local target local_host
            local_host=$(hostname)
            target="''${1:-$local_host}"
            if ! host_address "$target" >/dev/null; then
              echo "unknown fleet host: $target" >&2
              return 2
            fi
            if [ "$target" = "$local_host" ]; then
              debug_local
            else
              ssh_host "$target" fleet __debug-local
            fi
          }

          case "''${1-}" in
            ""|-h|--help) root_help ;;
            __debug-local) shift; [ "$#" -eq 0 ] || exit 2; debug_local ;;
            commands)
              shift
              case "''${1-}" in -h|--help) cmd_help commands ;; *) cmd_commands "$@" ;; esac
              ;;
            health)
              shift
              if [ "''${1-}" = probe ]; then
                shift
                case "''${1-}" in -h|--help) cmd_help health probe ;; *) cmd_health_probe "$@" ;; esac
              else
                case "''${1-}" in -h|--help) cmd_help health ;; *) cmd_health "$@" ;; esac
              fi
              ;;
            debug)
              shift
              case "''${1-}" in -h|--help) cmd_help debug ;; *) cmd_debug "$@" ;; esac
              ;;
            *)
              echo "unknown fleet command: $*" >&2
              root_help >&2
              exit 2
              ;;
          esac
        '';
      };
    in
    {
      options.modules.fleet-cli.package = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        description = "Fleet operations CLI";
      };

      config = {
        modules.fleet-cli.package = fleet;
        environment.systemPackages = [
          fleet
          pkgs.nix-output-monitor
          pkgs.nvd
        ];
      };
    };
}
