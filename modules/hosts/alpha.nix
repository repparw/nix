{
  den,
  inputs,
  ...
}:
{
  den.aspects.alpha = {
    includes = [
      den.aspects.locations._.home
      den.aspects.backup
      den.aspects.btrfs-maintenance
      den.aspects.logid
      den.aspects.media-stack
      den.aspects.monitoring
      den.aspects.notifications
      den.aspects.persistence
      den.aspects.workstation
      den.aspects.nixos-services._.firmware
      den.aspects.nixos-services._.vanta
    ];

    nixos =
      {
        config,
        lib,
        pkgs,
        modulesPath,
        ...
      }:
      let
        home = config.users.users.repparw.home;
        impermanent = config.environment ? persistence."/persist";
        # Live-compatibility pins (see the `disko` block below). The current
        # disk has no usable GPT PARTLABELs (`/dev/disk/by-partlabel` does not
        # exist on alpha; p2 has none), so Disko's by-partlabel devices cannot
        # boot it as-is. These by-uuid paths keep the evaluated config identical
        # to the pre-Disko one until an explicit relabel/reinstall replaces them.
        btrfsRootDevice = "/dev/disk/by-uuid/1337eff3-56ef-4918-8726-b5d0f3c3c041";
        espDevice = "/dev/disk/by-uuid/FBF2-5114";
        luksDevice = "/dev/disk/by-uuid/25e33edd-ba4c-484b-be6c-3949e17f7d60";
        # Shared by the Disko layout and the live pins below. Disko appends
        # `subvol=<name>` itself; the pins spell it first to preserve the exact
        # pre-Disko option order.
        btrfsMountOptions = [
          "noatime"
          "compress=zstd"
          "discard=async"
        ];
        mkBtrfsOptions = subvol: [ "subvol=${subvol}" ] ++ btrfsMountOptions;
        swapSizeMiB = 16384;
        homeBackup = config.home-manager.users.repparw.home.backup;
        projectState = [
          # Cloudflare encrypts its state, so the plaintext OpenTofu checks do not apply.
          "Projects/nix/infra/cloudflare/terraform.tfstate"
          "Projects/nix/infra/router/inventory.auto.tfvars"
          "Projects/work/ecoportal"
        ];
        criticalHomeState = [
          "Projects/nix/infra/terraform.tfstate"
          "Projects/nix/infra/router/terraform.tfstate"
        ];
        snapshotRoot = "/persist/.restic-home-snapshots";
        snapshot = "${snapshotRoot}/offsite";
        snapshotHome = "${snapshot}/${lib.removePrefix "/home/" home}";
        btrfs = lib.getExe pkgs.btrfs-progs;
        cleanupSnapshot = ''
          target=${lib.escapeShellArg snapshot}
          if [[ -L ${lib.escapeShellArg snapshotRoot} ]]; then
            echo "Refusing to use a symlink as the snapshot directory" >&2
            exit 1
          fi
          if [[ -e "$target" || -L "$target" ]]; then
            if [[ -L "$target" ]] || [[ "$(${btrfs} property get -ts "$target" ro)" != ro=true ]]; then
              echo "Refusing to delete unexpected snapshot path: $target" >&2
              exit 1
            fi
            ${btrfs} subvolume delete "$target"
          fi
        '';
        homeSnapshotBackup = {
          backupPrepareCommand = ''
            #!${pkgs.bash}/bin/bash
            set -euo pipefail
            ${cleanupSnapshot}
            ${pkgs.coreutils}/bin/install -d -m 0700 ${lib.escapeShellArg snapshotRoot}
            ${btrfs} subvolume snapshot -r /home "$target"

            # Reuse the seen markers so loss of previously selected state still fails the job.
            markers=/var/lib/home-state-backup/.critical-seen
            for relative in ${lib.escapeShellArgs criticalHomeState}; do
              marker="$markers/''${relative//\//__}"
              state=${lib.escapeShellArg snapshotHome}/"$relative"
              if [[ ! -e "$state" && ! -L "$state" && ! -e "$marker" ]]; then
                continue
              fi
              if [[ "$(realpath -e -- "$state")" != "$state" ]] ||
                 [[ ! -f "$state" || -e "''${state%/*}/.''${state##*/}.lock.info" ]] ||
                 ! ${lib.getExe pkgs.jq} -se '
                   length == 1 and (.[0] |
                     (.version | type == "number") and
                     (.serial | type == "number") and
                     (.resources | type == "array")
                   )
                 ' "$state" >/dev/null; then
                echo "OpenTofu state is missing, locked, or invalid: $state" >&2
                exit 1
              fi
              ${pkgs.coreutils}/bin/install -d -m 0700 "$markers"
              ${pkgs.coreutils}/bin/touch "$marker"
            done
          '';
          backupCleanupCommand = ''
            #!${pkgs.bash}/bin/bash
            set -euo pipefail
            ${cleanupSnapshot}
          '';
          dynamicFilesFrom = import ../_home-backup.nix {
            inherit lib pkgs;
            home = snapshotHome;
            inherit (homeBackup) requiredDirectories;
            paths =
              homeBackup.paths
              ++ projectState
              ++ criticalHomeState
              ++ lib.concatMap (db: [
                db
                "${db}-wal"
                "${db}-journal"
              ]) homeBackup.sqlite;
            extraPaths = [ "${snapshot}/containers/config" ];
          };
        };
      in
      {
        imports = [
          (modulesPath + "/installer/scan/not-detected.nix")
          inputs.disko.nixosModules.disko
        ];

        nix.settings = {
          max-jobs = 2;
          cores = 3;
          min-free = 100 * 1024 * 1024 * 1024;
          max-free = 130 * 1024 * 1024 * 1024;
        };

        modules.backup = {
          liveHome = false;
          paths = [
            "/git"
            "/var/lib/bluetooth"
            "/var/lib/fail2ban"
            "/var/lib/fleet-unit-state"
            "/var/lib/home-state-backup"
            "/var/lib/iwd"
            "/var/lib/tailscale"
          ];
          excludes = map (suffix: "${snapshotHome}/${suffix}") (
            homeBackup.excludes
            ++ [
              "Documents/Memorias/**"
              "Projects/work/*/sandbox/tickets/**"
              "Projects/work/**/*.raw.*"
              "Projects/work/**/*vault*.json"
              "Projects/work/**/.env*"
              "**/*-shm"
            ]
          );
        };

        sops.secrets.nut-monitor = {
          sopsFile = ../../secrets/alpha/nut.sops.yaml;
          key = "password";
          restartUnits = [
            "upsd.service"
            "upsmon.service"
          ];
        };

        power.ups = {
          enable = true;
          mode = "standalone";
          ups.trv = {
            description = "TRV Sinus 1000";
            driver = "nutdrv_qx";
            port = "auto";
            # Check lsusb and nut-scanner -U before pinning vendorid/productid
            # in directives. Only set subdriver or protocol if upsc shows
            # that automatic Q1/QX detection fails.
          };
          users.monitor = {
            passwordFile = config.sops.secrets.nut-monitor.path;
            upsmon = "primary";
          };
          upsmon.monitor.trv = {
            system = "trv@localhost";
            user = "monitor";
            type = "primary";
          };
        };

        services.prometheus.exporters.nut = {
          enable = true;
          listenAddress = "127.0.0.1";
          nutVariables = [
            "battery.charge"
            "battery.runtime"
            "battery.voltage"
            "input.voltage"
            "output.voltage"
            "ups.load"
            "ups.status"
          ];
        };

        environment.etc."alloy/config.alloy".text = lib.mkAfter ''
          prometheus.scrape "nut" {
            targets         = [{ "__address__" = "127.0.0.1:${toString config.services.prometheus.exporters.nut.port}" }]
            metrics_path    = "/ups_metrics"
            forward_to      = [prometheus.remote_write.cloud.receiver]
            job_name        = "nut"
            scrape_interval = "60s"
          }
        '';

        modules.monitoring.health.disks = [
          {
            mount = if impermanent then "/persist" else "/";
            warn = 90;
            crit = 93;
          }
          {
            mount = "/mnt/hdd";
            sleeping = true;
            warn = 98;
            crit = 99;
          }
          {
            mount = "/mnt/seagate";
            sleeping = true;
            warn = 95;
            crit = 98;
          }
        ];

        modules.monitoring.agent.extraExcludedMounts = [
          "/mnt/hdd"
          "/mnt/seagate"
          "/home/containers/media/hdd"
          "/home/containers/media/seagate"
        ];

        boot = {
          kernelPackages = pkgs.linuxPackages_latest;
          initrd = {
            availableKernelModules = [
              "nvme"
              "xhci_pci"
              "ahci"
              "usbhid"
              "usb_storage"
              "uas"
              "sd_mod"
              "aesni_intel"
            ];
            # Disko (below) provides the rest of `cryptroot` from its LUKS
            # settings; only the device path is pinned to the live UUID.
            luks.devices.cryptroot.device = lib.mkForce luksDevice;
          };
          kernelModules = [ "kvm-amd" ];
          loader = {
            systemd-boot = {
              enable = true;
              consoleMode = "max";
              bootCounting.enable = true;
            };
            timeout = 1;
            efi.canTouchEfiVariables = true;
          };

          zswap.enable = true;
        };

        security.tpm2 = {
          enable = true;
          tctiEnvironment.enable = true;
        };

        virtualisation.vmVariant = {
          boot.zswap.enable = lib.mkForce false;
          boot.initrd.luks.devices = lib.mkForce { };
        };

        modules.persistence = {
          mutableAccounts = true;
          directories = [
            "/var/lib"
            "/var/log"
            "/git"
          ];
        };

        # Disko layout for the root NVMe only. `/mnt/hdd` and `/mnt/seagate`
        # below are deliberately outside it, so the generated Disko script can
        # never touch the secondary data disks.
        disko = {
          enableConfig = true;
          devices.nodev."/" = lib.mkIf impermanent {
            device = "tmpfs";
            fsType = "tmpfs";
            mountOptions = [
              "mode=0755"
              "size=50%"
            ];
          };
          devices.disk.main = {
            type = "disk";
            device = "/dev/disk/by-id/nvme-WD_Blue_SN570_1TB_21452E800497";
            content = {
              type = "gpt";
              partitions = {
                ESP = {
                  # Live ESP is 549M.
                  size = "549M";
                  type = "EF00";
                  content = {
                    type = "filesystem";
                    format = "vfat";
                    # Live vfat label.
                    extraArgs = [
                      "-n"
                      "BOOT"
                    ];
                    mountpoint = "/boot";
                    mountOptions = [
                      "fmask=0137"
                      "dmask=0027"
                    ];
                  };
                };
                luks = {
                  size = "100%";
                  content = {
                    type = "luks";
                    name = "cryptroot";
                    settings = {
                      allowDiscards = true;
                      bypassWorkqueues = true;
                      crypttabExtraOpts = [ "tpm2-device=auto" ];
                    };
                    content = {
                      type = "btrfs";
                      # Live Btrfs label.
                      extraArgs = [
                        "-L"
                        "nixos"
                      ];
                      subvolumes = {
                        "@" = {
                          name = "@";
                          mountpoint = if impermanent then "/persist" else "/";
                          mountOptions = btrfsMountOptions;
                        };
                        "@home" = {
                          name = "@home";
                          mountpoint = "/home";
                          mountOptions = btrfsMountOptions;
                        };
                        "@nix" = {
                          name = "@nix";
                          mountpoint = "/nix";
                          mountOptions = btrfsMountOptions;
                        };
                        "@persist" = lib.mkIf (!impermanent) {
                          name = "@persist";
                          mountpoint = "/persist";
                          mountOptions = btrfsMountOptions;
                        };
                        "@swap" = {
                          name = "@swap";
                          mountpoint = "/.swap";
                          mountOptions = [ "noatime" ];
                          swap.swapfile = {
                            size = "${toString swapSizeMiB}M";
                            path = "swapfile";
                          };
                        };
                      };
                    };
                  };
                };
              };
            };
          };
        };

        # Live-compatibility pins over Disko's generated config. Without the
        # device pins, the deployed system would use Disko's by-partlabel
        # devices (ESP/LUKS) and `/dev/mapper/cryptroot` (Btrfs), neither of
        # which matches the live disk. The option pins preserve the exact
        # pre-Disko lists and stop duplicate concatenation (notably with
        # btrfs-maintenance's identical `/` list). Remove these pins only
        # together with a relabel or reinstall that adopts Disko's devices.
        fileSystems = {
          # `mkForce` on options also overrides NixOS's automatic
          # `x-initrd.mount` for needed-for-boot mounts, so spell it out.
          "/" = lib.mkIf (!impermanent) {
            device = lib.mkForce btrfsRootDevice;
            options = lib.mkForce ([ "x-initrd.mount" ] ++ mkBtrfsOptions "@");
          };

          "/home" = {
            device = lib.mkForce btrfsRootDevice;
            options = lib.mkForce (mkBtrfsOptions "@home");
          };

          "/nix" = {
            device = lib.mkForce btrfsRootDevice;
            options = lib.mkForce ([ "x-initrd.mount" ] ++ mkBtrfsOptions "@nix");
          };

          "/persist" = {
            device = lib.mkForce btrfsRootDevice;
            options = lib.mkForce (
              [ "x-initrd.mount" ] ++ mkBtrfsOptions (if impermanent then "@" else "@persist")
            );
            neededForBoot = true;
          };

          "/.swap" = {
            device = lib.mkForce btrfsRootDevice;
            options = lib.mkForce [
              "subvol=@swap"
              "noatime"
            ];
          };

          # `fsType` and options come unchanged from Disko above.
          "/boot" = {
            device = lib.mkForce espDevice;
          };

          "/mnt/hdd" = {
            fsType = "btrfs";
            label = "HDD";
            options = [
              "noatime"
              "nodiratime"
              "nofail"
              "noauto"
              "x-systemd.automount"
              "x-systemd.idle-timeout=10min"
              "x-gvfs-trash"
            ];
          };

          "/mnt/seagate" = {
            device = "/dev/disk/by-uuid/979db05c-0fa9-4557-bd92-51f1d10eec3f";
            fsType = "ext4";
            options = [
              "noatime"
              "nodiratime"
              "nofail"
              "noauto"
              "nosuid"
              "nodev"
              "errors=remount-ro"
              "x-systemd.automount"
              "x-systemd.idle-timeout=10min"
              "x-gvfs-trash"
            ];
          };
        };

        nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
        hardware.amdgpu.overdrive = {
          enable = true;
          # Preserve the driver's 0xfff7bfff defaults and add only Overdrive (0x4000).
          ppfeaturemask = "0xfff7ffff";
        };
        hardware.cpu.amd.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
        powerManagement.cpuFreqGovernor = "powersave";

        # `mkForce` keeps this single sized entry instead of also merging
        # Disko's unsized swapfile entry for the same device.
        swapDevices = lib.mkForce [
          {
            device = "/.swap/swapfile";
            size = swapSizeMiB;
          }
        ];

        boot.kernel.sysctl."vm.swappiness" = 10;

        services = {
          displayManager.autoLogin.user = "repparw";
          lact.enable = true;
          moonshine.user = "repparw";
          udev.extraRules = ''
            # Disable USB autosuspend for Intel AX210 Bluetooth to fix sleep/wake
            ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="8087", ATTR{idProduct}=="0032", ATTR{power/control}="on"
          '';

        };

        services.restic.backups.offsite = homeSnapshotBackup;
        systemd.services.restic-backups-offsite.unitConfig.RequiresMountsFor = [
          "/home"
          "/persist"
        ];

        # The WD80EAZZ ignores the ATA standby timer (hdparm -S and smartctl
        # --set standby are clamped by a vendor minimum that never engages);
        # STANDBY IMMEDIATE (hdparm -y) is the only lever. Guard with findmnt
        # on the LABEL; findmnt reads mountinfo and must NOT touch the
        # automount (statvfs via mountpoint would reset the idle timer).
        systemd.services.hdd-spindown = {
          description = "Spin down media HDD when automounts are idle";
          serviceConfig.Type = "oneshot";
          script = ''
            if ${pkgs.util-linux}/bin/findmnt -S /dev/disk/by-label/HDD >/dev/null 2>&1; then
              exit 0
            fi
            ${pkgs.hdparm}/sbin/hdparm -y /dev/disk/by-label/HDD
          '';
        };

        systemd.timers.hdd-spindown = {
          description = "Periodic media HDD spindown sweep";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "*:0/5";
            Persistent = true;
          };
        };

        systemd.network = {
          links."40-eth0" = {
            matchConfig.OriginalName = "eth0";
            linkConfig.WakeOnLan = "magic";
          };
          networks = {
            "10-eth".linkConfig.RequiredForOnline = "routable";
            "20-wifi" = {
              matchConfig.Name = "wlan0";
              linkConfig.RequiredForOnline = "no";
              networkConfig.DHCP = "yes";
              dhcpV4Config = {
                RouteMetric = 3000;
                UseDNS = false;
              };
              dhcpV6Config.UseDNS = false;
              ipv6AcceptRAConfig.UseDNS = false;
            };
          };
        };
      };
  };

}
