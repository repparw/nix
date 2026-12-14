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
        stateRoot = "/run/home-state-backup";
        persistentStateDir = "/var/lib/home-state-backup";
        prepareHomeState = import ../_scripts/prepare-home-state.nix { inherit pkgs lib; } {
          inherit home stateRoot persistentStateDir;
          paths = config.modules.backup.homeState;
          excludes = config.modules.backup.homeStateExcludes;
          criticalPaths = config.modules.backup.homeStateCritical;
        };
        stageLockedRestic = import ../_scripts/stage-locked-restic.nix { inherit pkgs lib; } {
          lockFile = "${stateRoot}/.stage.lock";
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
          paths = [
            "/home/containers/backup"
            "/home/repparw/Pictures"
            "/home/repparw/Documents"
            "${stateRoot}/offsite"
          ];
          excludes = [
            "${config.users.users.repparw.home}/.config/heroic/**"
            "${config.users.users.repparw.home}/Documents/Memorias/**"
            "${config.users.users.repparw.home}/Projects/work/*/sandbox/tickets/**"
            "${config.users.users.repparw.home}/Projects/work/**/*.raw.*"
            "${config.users.users.repparw.home}/Projects/work/**/*vault*.json"
          ];
          homeState = [
            ".config/moonshine/"
            ".config/kdeconnect/"
            ".config/vicinae/settings.json"
            ".config/unity3d/"
            ".config/Wasteland3/"
            ".config/Loop_Hero/"
            ".config/Zelda64Recompiled/"
            ".config/godot/"
            ".config/vesktop/settings.json"
            ".config/vesktop/settings/"
            ".config/Moonlight Game Streaming Project/"
            ".config/codex/config.toml"
            ".config/codex/skills/"
            ".config/codex/plugins/"
            ".config/codex/goals_1.sqlite"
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
            "Projects/nix/infra/terraform.tfstate"
            "Projects/nix/infra/cloudflare/terraform.tfstate"
            "Projects/nix/infra/router/terraform.tfstate"
            "Projects/nix/infra/router/inventory.auto.tfvars"
            "Projects/work/ecoportal/"
            ".local/share/opencode/"
          ];
          homeStateExcludes = [
            "/.local/share/opencode/log/"
            "/.local/share/opencode/tool-output/"
            "/Projects/work/ecoportal/sandbox/tickets/"
          ];
          homeStateCritical = [
            "Projects/nix/infra/terraform.tfstate"
            "Projects/nix/infra/router/terraform.tfstate"
          ];
          homeStateExportScript = prepareHomeState;
          exports = {
            alpha-home = {
              unit = "home-state-backup-offsite.service";
              statusFile = "/run/home-state-backup/offsite/.export-status.json";
            };
          };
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
          # Keep SQLite VACUUM INTO exports in RAM, with bounded usage and
          # no swap writes. Ordinary home files go straight into Restic.
          # Sized for two simultaneous generations (published + staging) before
          # atomic swap; opencode.db alone is ~1.8 GiB.
          "${stateRoot}" = {
            device = "tmpfs";
            fsType = "tmpfs";
            options = [
              "size=8G"
              "mode=0700"
              "noswap"
              "nodev"
              "nosuid"
              "noexec"
            ];
          };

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

        # Back up selected ordinary home files in place. The exporter writes
        # this NUL-delimited list and the SQLite-only snapshot directory.
        # Claro inherits offsite's extraBackupArgs.
        services.restic.backups.offsite.extraBackupArgs = lib.mkAfter [
          "--files-from-raw=${stateRoot}/offsite/.home-files"
          "--exclude-file=${stateRoot}/offsite/.home-excludes"
        ];
        # Only the small SQLite export can be replaced during an upload.
        services.restic.backups.offsite.package = stageLockedRestic;
        services.restic.backups.claro.package = stageLockedRestic;

        # The mount must exist before the exporter or either Restic unit
        # can read its SQLite snapshots and generated file list.
        systemd.services.home-state-backup-offsite = {
          unitConfig.RequiresMountsFor = stateRoot;
          serviceConfig = {
            Type = "oneshot";
            StateDirectory = "home-state-backup";
            StateDirectoryMode = "0700";
            # Claro can hold the shared snapshot lock for the full upload.
            # Do not kill an otherwise safe publish while that reader runs.
            TimeoutStartSec = "infinity";
            ExecStart = "${prepareHomeState}";
          };
        };
        systemd.services.restic-backups-offsite.unitConfig.RequiresMountsFor = stateRoot;
        systemd.services.restic-backups-claro.unitConfig.RequiresMountsFor = stateRoot;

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
