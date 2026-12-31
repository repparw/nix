{
  den,
  ...
}:
{
  den.aspects.epsilon = {
    includes = [
      den.aspects.locations._.oci
      den.aspects.server
      den.aspects.monitoring
      den.aspects.monitoring._.dashboard
      den.aspects.notifications
      den.aspects.persistence
      den.aspects.repparw._.interactive
      den.aspects.backup
      den.aspects.backup._.services
      den.aspects.nixos-services._.edge
      den.aspects.nixos-services._.market-desk
      den.aspects.nixos-services._.tasks-mcp
      den.aspects.nixos-services._.automations
      den.aspects.nixos-services._.archisteamfarm
      den.aspects.nixos-services._.paperless
      den.aspects.nixos-services._.wealthfolio
    ];
    nixos =
      {
        config,
        pkgs,
        lib,
        ...
      }:
      {
        sops.secrets.claroReplicaPassword.sopsFile = ../../secrets/epsilon/users.sops.yaml;
        systemd.services.restic-copy-claro = {
          description = "Replicate verified Pi backups to Claro";
          after = [
            "network-online.target"
            "restic-backups-offsite.service"
          ];
          wants = [ "network-online.target" ];
          path = with pkgs; [
            restic
            rclone
            jq
          ];
          environment.GOMAXPROCS = "1";
          serviceConfig = {
            Type = "oneshot";
            DynamicUser = true;
            # A different UID cannot probe a root-owned process behind a local Restic lock.
            ProtectHostname = "yes:epsilon-restic-copy";
            StateDirectory = "restic-copy";
            RuntimeDirectory = "restic-copy";
            UMask = "0077";
            Nice = 17;
            IOSchedulingClass = "idle";
            MemoryMax = "1G";
            TimeoutStartSec = "110min";
            LoadCredential = [
              "drive:${config.sops.secrets.resticPassword.path}"
              "claro:${config.sops.secrets.claroReplicaPassword.path}"
              "producer:${config.services.restic.backups.offsite.rcloneConfigFile}"
            ];
          };
          script = ''
            export TMPDIR="$RUNTIME_DIRECTORY" RCLONE_CONFIG="$RUNTIME_DIRECTORY/rclone.conf"
            # Isolate OAuth refresh from both direct jobs.
            cp "$CREDENTIALS_DIRECTORY/producer" "$RCLONE_CONFIG"
            chmod 600 "$RCLONE_CONFIG"
            # During overlap the two seeds share 4 GiB. Leave room for lock and index writes.
            set -o pipefail
            used=$(rclone size claro:restic-v2 --json | jq -er '.bytes | numbers | select(. >= 0)')
            remaining=$((4 * 1024 * 1024 * 1024 - used - 32 * 1024 * 1024))
            if (( remaining <= 0 )); then
              echo "Claro replica allowance exhausted" >&2
              exit 1
            fi
            export RCLONE_MAX_TRANSFER="''${remaining}B" RCLONE_CUTOFF_MODE=HARD
            exec ${pkgs.runtimeShell} ${../scripts/backup/copy.sh} pi rclone:gd-crypt:restic/pi rclone:claro:restic-v2/pi
          '';
        };
        systemd.timers.restic-copy-claro = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "*-*-* 07:30:00";
            Persistent = true;
          };
        };

        modules.services.bridgePrefix = "10.231.137";
        # Preserve the addresses allocated after the former Hermes container.
        modules.services.reservedContainerOctets = [ 4 ];
        modules.monitoring.health.disks = [
          {
            mount = "/persist";
            warn = 70;
            crit = 85;
          }
        ];

        modules.persistence.mutableAccounts = true;

        services.resolved.settings.Resolve.DNSOverTLS = true;

        services.journald.settings.Journal.SystemMaxUse = "512M";

        # The inbox belongs to container UID 345 shifted by 327680.
        systemd.tmpfiles.rules = [ "d /var/lib/grafana-alert-triage 0700 328025 328025 - -" ];
        modules.persistence.directories = [
          {
            directory = "/var/lib/grafana-alert-triage";
            mode = "0700";
          }
          {
            directory = "/var/lib/credential-remediation";
            mode = "0700";
          }
          {
            directory = "/home/repparw";
            user = "repparw";
            group = "users";
            mode = "0700";
          }
          {
            directory = "/home/containers/config";
            user = "repparw";
            group = "users";
          }
          "/var/log"
        ];

        containers.glance.config.networking.hosts =
          let
            monitored = lib.attrValues (
              lib.filterAttrs (
                _: service:
                service.monitor
                && service.hostname != null
                && service.port != null
                && (service.healthcheck != null || !service.monitorThroughIngress)
              ) config.modules.services.definitions
            );
            fqdnsFor =
              lanEdge:
              map (service: "${service.hostname}.${config.modules.services.domain}") (
                lib.filter (service: service.lanEdge == lanEdge) monitored
              );
          in
          {
            "${config.containers.glance.localAddress}" = [ config.modules.services.domain ];
            "${config.modules.services.bridgePrefix}.1" = fqdnsFor false;
            "${builtins.getAttr config.modules.services.lanEdgeHost config.modules.services.hostAddresses}" =
              fqdnsFor true;
          };

        # Both store aliases become bind mounts after boot. Copy boot
        # assets to /boot so GRUB never derives paths from those mounts.
        boot.loader.grub = {
          copyKernels = true;
          mirroredBoots = lib.mkForce [
            {
              devices = [ "nodev" ];
              path = "/persist/boot";
              efiSysMountPoint = "/boot/efi";
            }
          ];
        };
        boot.initrd.systemd.mounts = [
          {
            where = "/sysroot/nix";
            what = "/sysroot/persist/nix";
            type = "none";
            options = "bind";
            requires = [ "sysroot-persist.mount" ];
            after = [ "sysroot-persist.mount" ];
            wantedBy = [ "initrd-fs.target" ];
          }
        ];
        boot.initrd.systemd.services.initrd-nixos-activation = {
          requires = [ "sysroot-nix.mount" ];
          after = [ "sysroot-nix.mount" ];
        };
        assertions = [
          {
            assertion = !(config.fileSystems ? "/nix");
            message = "epsilon: the initrd owns the /nix bind mount; declaring fileSystems.\"/nix\" breaks GRUB path resolution.";
          }
        ];

        fileSystems = {
          "/" = {
            device = "tmpfs";
            fsType = "tmpfs";
            options = [
              "x-initrd.mount"
              "mode=0755"
              "size=50%"
            ];
          };

          "/persist" = {
            device = "/dev/disk/by-partuuid/daa9a574-99f0-449e-b43a-463650870efb";
            fsType = "ext4";
            neededForBoot = true;
          };

          "/boot" = {
            device = "/persist/boot";
            fsType = "none";
            options = [ "bind" ];
            depends = [ "/persist" ];
          };

          "/boot/efi" = {
            device = "/dev/disk/by-uuid/4DD2-903D";
            fsType = "vfat";
          };
        };

        services.resolved.settings.Resolve.DNSStubListenerExtra =
          "${config.modules.services.bridgePrefix}.1";

        # Claim these links before systemd's generic 80-container-ve.network,
        # which would otherwise add an unrelated DHCP subnet and its own NAT.
        systemd.network.networks."10-nixos-container" = {
          matchConfig = {
            Kind = "veth";
            Name = "ve-*";
          };
          linkConfig = {
            RequiredForOnline = false;
            Unmanaged = true;
          };
        };

        boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
        networking.firewall.filterForward = true;
        networking.firewall.extraForwardRules = ''
          iifname "ve-*" oifname "eth0" accept comment "container internet egress"
          iifname "eth0" oifname "ve-*" ct state established,related accept comment "container internet replies"'';
        networking.firewall.extraInputRules = ''
          iifname "ve-*" ip daddr ${config.modules.services.bridgePrefix}.1 meta l4proto { tcp, udp } th dport 53 accept comment "container DNS"
        '';
        networking.nftables.tables.container-egress-nat = {
          family = "ip";
          content = ''
            chain postrouting {
              type nat hook postrouting priority 100; policy accept;
              ip saddr ${config.modules.services.bridgePrefix}.0/24 oifname { "eth0", "tailscale0" } masquerade
            }
          '';
        };

      };
  };

}
