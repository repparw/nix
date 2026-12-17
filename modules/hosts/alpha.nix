{
  den,
  lib,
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
      den.aspects.workstation
      den.aspects.nixos-services._.firmware
      den.aspects.nixos-services._.coredump-watch
      den.aspects.nixos-services._.free-model-watch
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
        btrfsRootDevice = "/dev/disk/by-uuid/1337eff3-56ef-4918-8726-b5d0f3c3c041";
        homeState = [
          ".config/moonshine/"
          ".config/kdeconnect/"
          ".config/vicinae/settings.json"
          ".config/unity3d/"
          ".config/Wasteland3/"
          ".config/Loop_Hero/"
          ".config/Zelda64Recompiled/"
          ".config/godot/"
          ".config/discord/settings.json"
          ".config/Moonlight Game Streaming Project/"
          ".config/codex/config.toml"
          ".config/codex/skills/"
          ".config/codex/plugins/"
          ".config/codex/goals_1.sqlite"
          ".config/codex/goals_1.sqlite-wal"
          ".config/codex/goals_1.sqlite-journal"
          ".t3/workflows/"
          ".config/opencode/plugins/"
          # Only personal Helium state worth recovering. Excludes cookies,
          # DIPS, caches and other live Chromium databases.
          ".config/net.imput.helium/Default/Bookmarks"
          ".config/net.imput.helium/Default/Preferences"
          ".config/net.imput.helium/Default/Sessions/"
          ".config/net.imput.helium/Local State"
          ".config/fish/fish_variables"
          ".config/mpv/watch_later"
          ".config/Raspberry Pi/Raspberry Pi Imager.conf"
          ".local/share/vicinae/metadata.json"
          ".local/share/vicinae/script-metadata.json"
          ".local/share/fish/fish_history"
          ".local/share/tmux/resurrect/"
          ".local/state/nvim/undo/"
          ".local/state/nvim/shada"
          ".local/state/nvim/file_frecency.bin"
          ".local/state/nvim/avante/"
          ".local/share/shadPS4/savedata/"
          ".local/share/shadPS4/keys.json"
          ".config/bbport-launcher/"
          "Games/bbport/source/data/bbport.ini"
          "Games/bbport/source/data/user/"
          # Cloudflare encrypts its state, so the plaintext OpenTofu checks do not apply.
          "Projects/nix/infra/cloudflare/terraform.tfstate"
          "Projects/nix/infra/router/inventory.auto.tfvars"
          "Projects/work/ecoportal/"
          ".local/share/opencode/"
        ];
        criticalHomeState = [
          "Projects/nix/infra/terraform.tfstate"
          "Projects/nix/infra/router/terraform.tfstate"
        ];
        snapshotRoot = "/persist/.restic-home-snapshots";
        snapshot = job: "${snapshotRoot}/${job}";
        snapshotHome = job: "${snapshot job}/${lib.removePrefix "/home/" home}";
        btrfs = lib.getExe pkgs.btrfs-progs;
        cleanupSnapshot = job: ''
          target=${lib.escapeShellArg (snapshot job)}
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
        homeSnapshotBackup = job: {
          backupPrepareCommand = ''
            #!${pkgs.bash}/bin/bash
            set -euo pipefail
            ${cleanupSnapshot job}
            ${pkgs.coreutils}/bin/install -d -m 0700 ${lib.escapeShellArg snapshotRoot}
            ${btrfs} subvolume snapshot -r /home "$target"

            # Reuse the seen markers so loss of previously selected state still fails the job.
            markers=/var/lib/home-state-backup/.critical-seen
            for relative in ${lib.escapeShellArgs criticalHomeState}; do
              marker="$markers/''${relative//\//__}"
              state=${lib.escapeShellArg (snapshotHome job)}/"$relative"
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
            ${cleanupSnapshot job}
          '';
          dynamicFilesFrom = ''
            #!${pkgs.bash}/bin/bash
            set -euo pipefail
            home=${lib.escapeShellArg (snapshotHome job)}
            for directory in "$home/Pictures" "$home/Documents"; do
              if [[ ! -d "$directory" || "$(realpath -e -- "$directory")" != "$directory" ]]; then
                echo "Expected a directory in the home snapshot: $directory" >&2
                exit 1
              fi
              printf '%s\n' "$directory"
            done
            for relative in ${
              lib.escapeShellArgs (map (lib.removeSuffix "/") (homeState ++ criticalHomeState))
            }; do
              path="$home/$relative"
              if [[ -e "$path" || -L "$path" ]] &&
                 [[ "$(realpath -e -- "''${path%/*}")" == "''${path%/*}" ]]; then
                printf '%s\n' "$path"
              fi
            done
          '';
        };
      in
      {
        imports = [ (modulesPath + "/installer/scan/not-detected.nix") ];

        modules.fleet-unit-state.retainedJobs = [
          "btrfs-health-root"
          "btrfs-scrub@"
          "jellyfin-backup"
        ];

        nix.settings = {
          max-jobs = 2;
          cores = 3;
          min-free = 100 * 1024 * 1024 * 1024;
          max-free = 130 * 1024 * 1024 * 1024;
        };

        modules.backup = {
          paths = [ "/home/containers/backup" ];
          excludes = map (suffix: "${snapshotHome "*"}/${suffix}") [
            ".config/heroic/**"
            "Documents/Memorias/**"
            "Projects/work/*/sandbox/tickets/**"
            "Projects/work/**/*.raw.*"
            "Projects/work/**/*vault*.json"
            ".local/share/opencode/log"
            ".local/share/opencode/tool-output"
            "**/*-shm"
          ];
        };

        modules.coredump-watch = {
          enable = true;
          mute = [ "wine64-preloader" ];
        };

        modules.monitoring.health.disks = [
          {
            mount = "/";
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

        modules.free-model-watch.enable = true;

        sops.secrets.vanta-owner-email = {
          sopsFile = ../../secrets + "/${config.networking.hostName}/vanta.sops.yaml";
          owner = "root";
          group = "root";
          mode = "0400";
          restartUnits = [ "vanta.service" ];
        };

        sops.secrets.vanta-agent-key = {
          sopsFile = ../../secrets + "/${config.networking.hostName}/vanta.sops.yaml";
          owner = "root";
          group = "root";
          mode = "0400";
          restartUnits = [ "vanta.service" ];
        };

        modules.vanta = {
          enable = true;
          ownerEmailFile = config.sops.secrets.vanta-owner-email.path;
          agentKeyFile = config.sops.secrets.vanta-agent-key.path;
        };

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
            luks.devices."cryptroot" = {
              device = "/dev/disk/by-uuid/25e33edd-ba4c-484b-be6c-3949e17f7d60";
              allowDiscards = true;
              bypassWorkqueues = true;
              crypttabExtraOpts = [ "tpm2-device=auto" ];
            };
          };
          kernelModules = [ "kvm-amd" ];
          loader = {
            systemd-boot = {
              enable = true;
              configurationLimit = 10;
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

        fileSystems = {
          "/" = {
            device = btrfsRootDevice;
            fsType = "btrfs";
          };

          "/home" = {
            device = btrfsRootDevice;
            fsType = "btrfs";
            options = [
              "subvol=@home"
              "noatime"
              "compress=zstd"
              "discard=async"
            ];
          };

          "/nix" = {
            device = btrfsRootDevice;
            fsType = "btrfs";
            options = [
              "subvol=@nix"
              "noatime"
              "compress=zstd"
              "discard=async"
            ];
          };

          "/persist" = {
            device = btrfsRootDevice;
            fsType = "btrfs";
            neededForBoot = true;
            options = [
              "subvol=@persist"
              "noatime"
              "compress=zstd"
              "discard=async"
            ];
          };

          # Separate subvolume so an active swapfile never blocks snapshots of `@`.
          # Do not pass `nodatacow` as a Btrfs mount option here: Btrfs mount options
          # are filesystem-wide, whereas `chattr +C /.swap` and `btrfs filesystem mkswapfile`
          # (invoked automatically by NixOS `swapDevices`) apply NOCOW + no-compression
          # strictly to `@swap` and its swapfile.
          "/.swap" = {
            device = btrfsRootDevice;
            fsType = "btrfs";
            options = [
              "subvol=@swap"
              "noatime"
            ];
          };

          "/boot" = {
            device = "/dev/disk/by-uuid/FBF2-5114";
            fsType = "vfat";
            options = [
              "fmask=0137"
              "dmask=0027"
            ];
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
        hardware.cpu.amd.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
        powerManagement.cpuFreqGovernor = "powersave";

        swapDevices = [
          {
            device = "/.swap/swapfile";
            size = 4096;
          }
        ];

        boot.kernel.sysctl."vm.swappiness" = 10;

        services = {
          displayManager.autoLogin.user = "repparw";
          moonshine.user = "repparw";
          udev.extraRules = ''
            # Disable USB autosuspend for Intel AX210 Bluetooth to fix sleep/wake
            ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="8087", ATTR{idProduct}=="0032", ATTR{power/control}="on"
          '';

        };

        services.restic.backups = lib.genAttrs [ "offsite" "claro" ] homeSnapshotBackup;
        systemd.services.restic-backups-offsite.unitConfig.RequiresMountsFor = "/home /persist";
        systemd.services.restic-backups-claro.unitConfig.RequiresMountsFor = "/home /persist";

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
            "10-eth" = {
              dns = [
                "1.1.1.1"
                "1.0.0.1"
              ];
              linkConfig.RequiredForOnline = "routable";
            };
            "20-wifi" = {
              matchConfig.Name = "wlan0";
              linkConfig.RequiredForOnline = "no";
              networkConfig = {
                DHCP = "yes";
                Domains = "~.";
              };
              dhcpV4Config.RouteMetric = 3000;
            };
          };
        };

        services.resolved.settings.Resolve.DNSOverTLS = true;

      };
  };

}
