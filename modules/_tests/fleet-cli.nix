{
  inputs,
  pkgs,
}:
let
  fleetCli = inputs.self.nixosConfigurations.alpha.config.modules.fleet-cli.package;
in
pkgs.runCommand "check-fleet-cli"
  {
    nativeBuildInputs = [
      fleetCli
      pkgs.jq
      pkgs.python3
      pkgs.bash
      pkgs.git
      pkgs.util-linux
      pkgs.shellcheck
    ];
  }
  ''
    fleet --help >/dev/null
    fleet health --help >/dev/null

    registry=$(fleet commands --json)
    printf '%s\n' "$registry" | jq -e 'type == "array" and length > 0' >/dev/null

    while IFS= read -r row; do
      usage=$(printf '%s' "$row" | jq -r .usage)
      mapfile -t path < <(printf '%s' "$row" | jq -r '.path[]')
      help=$(fleet "''${path[@]}" --help)
      grep -F "Usage: $usage" <<< "$help" >/dev/null
    done < <(printf '%s\n' "$registry" | jq -c '.[]')

    ! fleet commands nope >/dev/null 2>&1
    ! fleet health --nope >/dev/null 2>&1
    ! fleet backup status >/dev/null 2>&1
    ! fleet debug not-a-host >/dev/null 2>&1

    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    now=1700000000

    cat >"$tmp/healthy.prom" <<EOF
    fleet_failed_units 0
    fleet_reboot_required 0
    fleet_required_unit_active{name="sshd.service"} 1
    fleet_backup_last_success_timestamp_seconds $((now - 3600))
    fleet_backup_export_complete{export="postgres"} 1
    fleet_health_collection_timestamp_seconds{collector="host"} $((now - 30))
    EOF
    cat >"$tmp/failed-backup.prom" <<EOF
    fleet_failed_units 1
    fleet_failed_unit{name="restic-backups-offsite.service"} 1
    fleet_reboot_required 1
    fleet_required_unit_active{name="sshd.service"} 1
    fleet_backup_last_success_timestamp_seconds $((now - 7200))
    fleet_backup_export_complete{export="postgres"} 0
    fleet_health_collection_timestamp_seconds{collector="host"} $((now - 45))
    EOF
    cat >"$tmp/stale.prom" <<EOF
    fleet_failed_units 0
    fleet_reboot_required 0
    fleet_required_unit_active{name="sshd.service"} 1
    fleet_backup_last_success_timestamp_seconds $((now - 3600))
    fleet_health_collection_timestamp_seconds{collector="host"} $((now - 600))
    EOF
    cat >"$tmp/never-backup.prom" <<EOF
    fleet_failed_units 0
    fleet_reboot_required 0
    fleet_required_unit_active{name="sshd.service"} 1
    fleet_backup_last_success_timestamp_seconds 0
    fleet_health_collection_timestamp_seconds{collector="host"} $((now - 20))
    EOF

    printf '#!/bin/sh\necho "ssh called in --local" >&2; exit 99\n' >"$tmp/fail-ssh"
    cat >"$tmp/mock-ssh" <<EOF
    #!/bin/sh
    prev=""
    target=""
    for arg in "\$@"; do
      case "\$arg" in *@*) echo "unexpected user@: \$arg" >&2; exit 98 ;; esac
      if [ "\$arg" = cat ]; then target="\$prev"; break; fi
      prev="\$arg"
    done
    case "\$target" in
      100.75.79.3) echo "ssh: connect to host \$target port 22: Connection timed out" >&2; exit 255 ;;
      *) cat "$tmp/healthy.prom" ;;
    esac
    EOF
    chmod +x "$tmp/fail-ssh" "$tmp/mock-ssh"

    check_health() {
      local metrics="$1" ssh_bin="$2" want_rc="$3" jq_expr="$4" want_text="$5"
      shift 5
      local rc=0 out_json out_text
      out_json=$(FLEET_HEALTH_LOCAL_HOST=alpha FLEET_HEALTH_NOW="$now" \
        FLEET_HEALTH_METRICS_PATH="$metrics" FLEET_HEALTH_SSH_BIN="$ssh_bin" \
        fleet health "$@" --json) || rc=$?
      [ "$rc" -eq "$want_rc" ]
      rc=0
      out_text=$(FLEET_HEALTH_LOCAL_HOST=alpha FLEET_HEALTH_NOW="$now" \
        FLEET_HEALTH_METRICS_PATH="$metrics" FLEET_HEALTH_SSH_BIN="$ssh_bin" \
        fleet health "$@") || rc=$?
      [ "$rc" -eq "$want_rc" ]
      printf '%s\n' "$out_json" | jq -e "$jq_expr" >/dev/null
      grep -F "$want_text" <<< "$out_text" >/dev/null
    }

    # Healthy host (--local makes zero SSH calls; text and --json agree)
    check_health "$tmp/healthy.prom" "$tmp/fail-ssh" 0 \
      '.status == "healthy" and .local_only == true and .hosts[0].backup.status == "healthy"' \
      $'alpha\thealthy\tfailed=0\trequired=1/1\treboot=no\tbackup=ok(60m)\tage=30s' --local

    # Failed backup (retained failed unit + incomplete export)
    check_health "$tmp/failed-backup.prom" "$tmp/fail-ssh" 1 \
      '.status == "unhealthy" and .hosts[0].backup.status == "failed" and .hosts[0].backup.incomplete_exports == ["postgres"]' \
      $'alpha\tunhealthy\tfailed=1(restic-backups-offsite.service)\trequired=1/1\treboot=yes\tbackup=failed(2h)\tage=45s' --local

    # Stale, missing, and never-succeeded data are always unknown (never healthy)
    for path in "$tmp/stale.prom" "$tmp/missing.prom" "$tmp/never-backup.prom"; do
      check_health "$path" "$tmp/fail-ssh" 1 \
        '.status == "unknown" and .hosts[0].status == "unknown"' \
        $'alpha\tunknown\t' --local
    done

    # Unreachable peer over ordinary SSH (no root@), mixed fleet text and --json agree
    check_health "$tmp/healthy.prom" "$tmp/mock-ssh" 1 \
      '.status == "unknown" and .local_only == false and (.hosts[] | select(.host == "alpha") | .status == "healthy") and (.hosts[] | select(.host == "pi") | .status == "unknown" and .reachable == false)' \
      $'pi\tunknown\tfailed=unknown\trequired=unknown\treboot=unknown\tbackup=unknown\tdetail=unreachable:'

    python3 ${../scripts/fleet-reboot-required.test.py} ${../scripts/fleet-reboot-required.sh}
    touch $out
  ''
