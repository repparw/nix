{
  den,
  inputs,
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
      let
        # Live-compatibility pins (see the `disko` block below). The live
        # disk has no GPT PARTLABELs (`/dev/disk/by-partlabel` does not exist
        # on epsilon), so Disko's by-partlabel devices cannot boot it as-is.
        # These paths keep the evaluated config identical to the pre-Disko
        # one until an explicit relabel/reinstall replaces them.
        persistDevice = "/dev/disk/by-partuuid/daa9a574-99f0-449e-b43a-463650870efb";
        espDevice = "/dev/disk/by-uuid/4DD2-903D";
        espPartDevice = config.disko.devices.disk.main.content.partitions.ESP.device;
        rootMountPoint = config.disko.rootMountPoint;
        discordNotify =
          (import ../_services/lib.nix { inherit lib pkgs; }).mkDiscordNotify
            config.modules.services.discordChannelId;
        claroSpace = pkgs.writeShellApplication {
          name = "claro-space";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.rclone
            pkgs.jq
            discordNotify
          ];
          text = ''
            free=$(timeout 45s rclone --config ${config.services.restic.backups.offsite.rcloneConfigFile} about claro: --json |
              jq -ser 'select(length == 1) | .[0].free | numbers | select(. >= 0 and . == floor)')
            if (( free <= 4 * 1024 * 1024 * 1024 )); then
              discord-notify post "Low Claro backup space: $((free / 1024 / 1024)) MiB free." >/dev/null
            fi
          '';
        };
      in
      {
        imports = [ inputs.disko.nixosModules.disko ];

        sops.secrets.claroReplicaPassword.sopsFile = ../../secrets/epsilon/users.sops.yaml;
        systemd.services.restic-copy-claro = {
          description = "Replicate verified Drive backups to Claro";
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
          environment.CLARO_REPLICAS = "pi epsilon alpha";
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
            # Restic holds two repository indexes while copying.
            MemoryMax = "2G";
            TimeoutStartSec = "340min";
            # Check once even on copy failure. Keep the bot token root-only and preserve the copy result.
            ExecStopPost = "-+${lib.getExe claroSpace}";
            LoadCredential = [
              "drive:${config.sops.secrets.resticPassword.path}"
              "claro:${config.sops.secrets.claroReplicaPassword.path}"
              "producer:${config.services.restic.backups.offsite.rcloneConfigFile}"
            ];
          };
          script = ''
            export TMPDIR="$RUNTIME_DIRECTORY" RCLONE_CONFIG="$RUNTIME_DIRECTORY/rclone.conf"
            export RESTIC_CACHE_DIR="$RUNTIME_DIRECTORY/cache"
            # Isolate OAuth refresh from the Drive producer.
            cp "$CREDENTIALS_DIRECTORY/producer" "$RCLONE_CONFIG"
            chmod 600 "$RCLONE_CONFIG"
            failed=0
            for host in $CLARO_REPLICAS; do
              timeout -k 1m 110m ${pkgs.runtimeShell} ${../scripts/backup/copy.sh} \
                "$host" "rclone:gd-crypt:restic/$host" "rclone:claro:restic-v2/$host" || failed=1
            done
            exit "$failed"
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

        # Disko layout for the boot disk only. The live OCI disk also has an
        # unmounted 923M ext4 partition labelled BOOT (sda16) that NixOS never
        # references; it is intentionally not modelled, so a reinstall gives
        # its space to `persist`. No EF02 partition is declared, so Disko does
        # not inject GRUB `devices`/`efiSupport` settings (see above).
        disko = {
          enableConfig = true;
          devices = {
            disk.main = {
              type = "disk";
              device = "/dev/disk/by-id/scsi-360b7eb0614b748e6b7adc181bbe804d2";
              content = {
                type = "gpt";
                partitions = {
                  ESP = {
                    # Live ESP is 99M.
                    size = "99M";
                    type = "EF00";
                    content = {
                      type = "filesystem";
                      format = "vfat";
                      # Live vfat label.
                      extraArgs = [
                        "-n"
                        "UEFI"
                      ];
                      mountpoint = "/boot/efi";
                      mountOptions = [ "defaults" ];
                    };
                  };
                  persist = {
                    size = "100%";
                    content = {
                      type = "filesystem";
                      format = "ext4";
                      # Live ext4 label.
                      extraArgs = [
                        "-L"
                        "cloudimg-rootfs"
                      ];
                      mountpoint = "/persist";
                      # The only live option; NixOS auto-adds it again for
                      # needed-for-boot mounts, so the pin below forces the
                      # single-element list.
                      mountOptions = [ "x-initrd.mount" ];
                      # Disko mounts `/boot/efi` before `/persist` (no ordering
                      # edge between them) and cannot declare `/nix` without
                      # violating the `!(fileSystems ? "/nix")` assertion. Bind
                      # `/boot` and `/nix` from `/persist` and remount the ESP on
                      # top of `/boot` so `nixos-install` writes kernels and the
                      # store onto persistent storage.
                      postMountHook = ''
                        mkdir -p "${rootMountPoint}/persist/boot/efi" \
                          "${rootMountPoint}/persist/nix" \
                          "${rootMountPoint}/boot" \
                          "${rootMountPoint}/nix"
                        if ! findmnt "$device" "${rootMountPoint}/boot" >/dev/null 2>&1; then
                          if findmnt "${espPartDevice}" "${rootMountPoint}/boot/efi" >/dev/null 2>&1; then
                            umount "${rootMountPoint}/boot/efi"
                          fi
                          mount --bind "${rootMountPoint}/persist/boot" "${rootMountPoint}/boot"
                        fi
                        if ! findmnt "${espPartDevice}" "${rootMountPoint}/boot/efi" >/dev/null 2>&1; then
                          mount "${espPartDevice}" "${rootMountPoint}/boot/efi" \
                            -t vfat -o defaults
                        fi
                        if ! findmnt "$device" "${rootMountPoint}/nix" >/dev/null 2>&1; then
                          mount --bind "${rootMountPoint}/persist/nix" "${rootMountPoint}/nix"
                        fi
                      '';
                      preUnmountHook = ''
                        if findmnt "$device" "${rootMountPoint}/persist" >/dev/null 2>&1; then
                          if findmnt "$device" "${rootMountPoint}/nix" >/dev/null 2>&1; then
                            umount "${rootMountPoint}/nix"
                          fi
                          if findmnt "${espPartDevice}" "${rootMountPoint}/boot/efi" >/dev/null 2>&1; then
                            umount "${rootMountPoint}/boot/efi"
                          fi
                          if findmnt "$device" "${rootMountPoint}/boot" >/dev/null 2>&1; then
                            umount "${rootMountPoint}/boot"
                          fi
                        fi
                      '';
                    };
                  };
                };
              };
            };
            nodev."/" = {
              fsType = "tmpfs";
              mountpoint = "/";
              mountOptions = [
                "x-initrd.mount"
                "mode=0755"
                "size=50%"
              ];
            };
          };
        };

        # Live-compatibility pins over Disko's generated config, plus the
        # runtime `/boot` bind mount (Disko hooks handle `/boot` and `/nix`
        # binds during install/mount). Without the device pins, the deployed
        # system would use Disko's by-partlabel devices, which do not exist on
        # the live disk. Remove the pins only together with a relabel or
        # reinstall that adopts Disko's devices.
        fileSystems = {
          "/persist" = {
            device = lib.mkForce persistDevice;
            # `mkForce` also overrides NixOS's automatic duplicate
            # `x-initrd.mount` for needed-for-boot mounts, so spell it out.
            options = lib.mkForce [ "x-initrd.mount" ];
            neededForBoot = true;
          };

          "/boot" = {
            device = "/persist/boot";
            fsType = "none";
            options = [ "bind" ];
            depends = [ "/persist" ];
          };

          "/boot/efi" = {
            device = lib.mkForce espDevice;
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
