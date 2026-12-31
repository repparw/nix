{
  den,
  ...
}:
{
  flake-file.inputs.hermes-agent = {
    url = "github:NousResearch/hermes-agent";
    inputs.nixpkgs.follows = "nixpkgs";
  };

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
      den.aspects.nixos-services._.hermes
      den.aspects.nixos-services._.grafana-alert-triage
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
        sops.secrets.rcloneClarodrive.sopsFile = ../../secrets/rclone.sops.yaml;
        sops.secrets.rcloneClarodriveUser.sopsFile = ../../secrets/rclone.sops.yaml;
        sops.secrets.rcloneClarodriveUrl.sopsFile = ../../secrets/rclone.sops.yaml;
        sops.templates."claro.conf".content = ''
          [claro]
          type = webdav
          vendor = nextcloud
          url = ${config.sops.placeholder.rcloneClarodriveUrl}
          user = ${config.sops.placeholder.rcloneClarodriveUser}
          pass = ${config.sops.placeholder.rcloneClarodrive}
        '';
        systemd.services.restic-copy-claro = {
          startLimitIntervalSec = 12 * 60 * 60;
          startLimitBurst = 3;
          description = "Copy verified Drive captures to independent Claro repositories";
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
            # Restic mistakes EPERM when probing a root-owned local lock for a dead process.
            ProtectHostname = "yes:epsilon-restic-copy";
            StateDirectory = "restic-copy";
            RuntimeDirectory = "restic-copy";
            UMask = "0077";
            Nice = 15;
            MemoryMax = "2G";
            TimeoutStartSec = "6h";
            Restart = "on-failure";
            RestartSec = "2h";
            LoadCredential = [
              "drive:${config.sops.secrets.resticPassword.path}"
              "claro:${config.sops.secrets.claroReplicaPassword.path}"
              "producer:${config.services.restic.backups.offsite.rcloneConfigFile}"
              "webdav:${config.sops.templates."claro.conf".path}"
            ];
          };
          script = ''
            # OAuth refresh needs a writable config. Discard it with the runtime directory.
            export RCLONE_CONFIG="$RUNTIME_DIRECTORY/rclone.conf"
            export TMPDIR="$RUNTIME_DIRECTORY"
            cat "$CREDENTIALS_DIRECTORY/producer" "$CREDENTIALS_DIRECTORY/webdav" > "$RCLONE_CONFIG"
            failed=0
            for host in pi epsilon alpha; do
              timeout -k 1m 110m ${pkgs.runtimeShell} ${../scripts/backup/copy.sh} "$host" \
                "rclone:gd-crypt:restic/$host" "rclone:claro:restic-v2/$host" || failed=1
            done
            exit "$failed"
          '';
        };
        systemd.timers.restic-copy-claro = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "*-*-* 05:00:00";
            # Revalidate after a reboot because the freshness timestamps are ephemeral.
            OnBootSec = "15min";
            Persistent = true;
          };
        };

        sops.secrets.grafana-alert-triage-token = {
          sopsFile = ../../secrets + "/${config.networking.hostName}/grafana-alert-triage.sops.yaml";
          restartUnits = [ "grafana-alert-triage.service" ];
        };
        modules.grafana-alert-triage = {
          enable = true;
          tokenFile = config.sops.secrets.grafana-alert-triage-token.path;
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

        services.journald.settings.Journal.SystemMaxUse = "512M";

        modules.persistence.directories = [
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
          iifname "eth0" oifname "ve-*" ct state established,related accept comment "container internet replies"
          iifname "ve-glance" oifname "tailscale0" ip daddr { ${config.modules.services.hostAddresses.alpha}, ${config.modules.services.hostAddresses.pi} } accept comment "glance monitor checks via tailscale"
          iifname "ve-hermes" oifname "tailscale0" ip daddr { ${config.modules.services.hostAddresses.alpha}, ${config.modules.services.hostAddresses.pi} } accept comment "hermes egress to home hosts via tailscale"
          iifname "tailscale0" oifname { "ve-glance", "ve-hermes" } ct state established,related accept comment "container tailscale replies"
        '';
        networking.firewall.extraInputRules = ''
          iifname "ve-glance" ip daddr ${config.modules.services.bridgePrefix}.1 tcp dport 443 accept comment "Glance local HTTPS service probes"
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
