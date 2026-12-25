{ ... }:
{
  den.aspects.btrfs-maintenance = {
    nixos =
      { pkgs, ... }:
      let
        root = "/";
        hdd = "/mnt/hdd";
        minUnallocatedGiB = 10;
        metadataCriticalPercent = 97;
        globalReserveMaxConsecutive = 3;
      in
      {
        fileSystems.${root}.options = [
          "subvol=@"
          "noatime"
          "compress=zstd"
          "discard=async"
        ];

        services.btrfs.autoScrub = {
          enable = true;
          fileSystems = [
            root
            hdd
          ];
          interval = "monthly";
        };

        systemd.services.btrfs-health-root = {
          description = "Reclaim low-usage root btrfs chunks and check allocation health";
          documentation = [ "man:btrfs-filesystem(8)" ];
          serviceConfig = {
            Type = "oneshot";
            StateDirectory = "btrfs-health-root";
            TimeoutStartSec = "infinity";
            IOSchedulingClass = "idle";
            Nice = 10;
          };
          path = with pkgs; [
            btrfs-progs
            coreutils
            gawk
          ];
          script = ''
            set -euo pipefail

            read_usage() {
              local parsed
              if ! parsed="$(
                btrfs filesystem usage -b ${root} | awk '
                  /^[[:space:]]*Device unallocated:/ { unallocated = $3; next }
                  /^Metadata,DUP:/ {
                    val = $0
                    sub(/^.*\(/, "", val)
                    sub(/%\).*$/, "", val)
                    metadata = val
                    next
                  }
                  /Global reserve:/ {
                    val = $0
                    sub(/^.*\(used: /, "", val)
                    sub(/\).*$/, "", val)
                    reserve = val
                    next
                  }
                  /Free \(estimated\):/ { estimated = $3; next }
                  END {
                    if (unallocated !~ /^[0-9]+$/ ||
                        metadata !~ /^[0-9]+([.][0-9]+)?$/ ||
                        reserve !~ /^[0-9]+$/ ||
                        estimated !~ /^[0-9]+$/) {
                      exit 1
                    }
                    print unallocated, metadata, reserve, estimated
                  }
                '
              )"; then
                echo "cannot parse root btrfs allocation health from byte-mode usage" >&2
                exit 1
              fi

              read -r unallocated_bytes metadata_pct global_reserve_used estimated_free_bytes <<< "$parsed"
            }

            min_unallocated_bytes=${toString (minUnallocatedGiB * 1024 * 1024 * 1024)}
            read_usage
            if awk "BEGIN { exit !($unallocated_bytes < $min_unallocated_bytes) }"; then
              btrfs balance start -dusage=0 -musage=0 ${root}
              read_usage
              if awk "BEGIN { exit !($unallocated_bytes < $min_unallocated_bytes &&
                  $estimated_free_bytes >= 2 * $min_unallocated_bytes &&
                  $metadata_pct < ${toString metadataCriticalPercent} && $global_reserve_used == 0) }"; then
                btrfs balance start -dusage=25,limit=8 ${root}
                read_usage
              fi
            fi

            failed=0

            if awk "BEGIN { exit !($unallocated_bytes < ${
              toString (minUnallocatedGiB * 1024 * 1024 * 1024)
            }) }"; then
              echo "root btrfs unallocated space is low: ''${unallocated_bytes} bytes < ${toString minUnallocatedGiB} GiB"
              failed=1
            fi

            if awk "BEGIN { exit !($metadata_pct >= ${toString metadataCriticalPercent}) }"; then
              echo "root btrfs metadata allocation is high: ''${metadata_pct}% >= ${toString metadataCriticalPercent}%"
              failed=1
            fi

            reserve_count_file="$STATE_DIRECTORY/global-reserve-count"
            if awk "BEGIN { exit !($global_reserve_used == 0) }"; then
              printf '0\n' > "$reserve_count_file"
            else
              count=0
              [ -f "$reserve_count_file" ] && count="$(cat "$reserve_count_file")"
              count="$((count + 1))"
              printf '%s\n' "$count" > "$reserve_count_file"

              if [ "$count" -ge ${toString globalReserveMaxConsecutive} ]; then
                echo "root btrfs global reserve has been in use for $count consecutive checks: $global_reserve_used"
                failed=1
              else
                echo "root btrfs global reserve is currently in use: $global_reserve_used ($count/${toString globalReserveMaxConsecutive})"
              fi
            fi

            exit "$failed"
          '';
        };

        systemd.timers.btrfs-health-root = {
          description = "Daily root btrfs allocation health check";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "daily";
            Persistent = true;
            RandomizedDelaySec = "30m";
          };
        };
      };
  };
}
