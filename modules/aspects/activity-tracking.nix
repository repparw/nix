{ den, ... }:
{
  den.aspects.activity-tracking = {
    homeManager =
      {
        config,
        lib,
        pkgs,
        osConfig,
        ...
      }:
      let
        hostName = osConfig.networking.hostName;
        awDataDir = "${config.xdg.dataHome}/activitywatch";
        syncDir = "${awDataDir}/sync-outbox";
        lockFile = "${awDataDir}/.sync-outbox.lock";
        remote = "${config.home.username}@${osConfig.modules.services.hostAddresses.epsilon}";
        remoteStaging = "${remote}:.local/share/activitywatch/sync-${hostName}.staging/";

        # nixpkgs builds only aw-server from 0.14.2 (aw-sync is broken there);
        # use the matching-version local aw-sync package instead. Its CLI is
        # `sync --mode ...`; the old 0.13 advanced subcommand is gone.
        awSync = pkgs.callPackage ../_packages/aw-sync.nix { };

        # Only the personal-profile Firefox web bucket leaves this machine.
        # The web extension is enrolled only in the personal Firefox profile
        # (see gui/browser.nix), never by global browser policy. Note the
        # limit of that control: the extension's bucket id is the same
        # (aw-watcher-web-firefox_<host>) for every Firefox profile on this
        # host, so bucket filtering cannot separate a personal profile from
        # a mixed-in work profile once the extension is enabled there. Keep
        # the extension disabled or absent in any work profile; do not rely
        # on this allowlist for profile separation. The standalone window
        # bucket (aw-watcher-window_*) and AFK bucket stay local too:
        # Wayland window titles can contain work data.
        syncedBuckets = [
          "aw-watcher-web-firefox_${hostName}"
          "aw-watcher-web-firefox"
        ];
        sync = pkgs.writeShellApplication {
          name = "activitywatch-sync";
          runtimeInputs = [
            pkgs.openssh
            pkgs.rsync
            pkgs.util-linux
          ];
          text = ''
            umask 077
            mkdir -p ${lib.escapeShellArg syncDir}
            exec 9>${lib.escapeShellArg lockFile}
            flock 9
            ${lib.getExe awSync} --sync-dir ${lib.escapeShellArg syncDir} sync --mode push --buckets ${lib.escapeShellArg (lib.concatStringsSep "," syncedBuckets)}
            export RSYNC_RSH="ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=15"
            rsync -rt --delete --chmod=D700,F600 --mkpath ${
              lib.escapeShellArg (syncDir + "/")
            } ${lib.escapeShellArg remoteStaging}
            ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=15 ${lib.escapeShellArg remote} activitywatch-import ${lib.escapeShellArg hostName}
          '';
        };
      in
      {
        services.activitywatch = {
          enable = true;
          package = pkgs.aw-server-rust;
          extraOptions = [
            "--host"
            "127.0.0.1"
          ];
        };

        # The Wayland watcher supplies both window and AFK buckets. Neither is
        # in syncedBuckets above, so neither ever leaves this machine.
        systemd.user.services.activitywatch-wayland = {
          Unit = {
            Description = "ActivityWatch Wayland window and idle watcher";
            After = [ "graphical-session.target" ];
            PartOf = [ "graphical-session.target" ];
            StartLimitIntervalSec = 0;
          };
          Service = {
            ExecStart = lib.getExe pkgs.aw-watcher-window-wayland;
            Restart = "on-failure";
            RestartSec = 5;
            UMask = "0077";
            LockPersonality = true;
            NoNewPrivileges = true;
            RestrictNamespaces = true;
          };
          Install.WantedBy = [ "graphical-session.target" ];
        };

        systemd.user.services.activitywatch.Service.UMask = "0077";

        # Keep the authoritative desktop database local. Retry transfers
        # periodically; no network connection is required for collection.
        systemd.user.services.activitywatch-sync = {
          Unit = {
            Description = "Sync desktop ActivityWatch data to Epsilon";
            After = [ "activitywatch.service" ];
            Wants = [ "activitywatch.service" ];
          };
          Service = {
            Type = "oneshot";
            ExecStart = lib.getExe sync;
            UMask = "0077";
            TimeoutStartSec = "10min";
          };
        };
        systemd.user.timers.activitywatch-sync = {
          Timer = {
            OnStartupSec = "5min";
            OnUnitInactiveSec = "15min";
          };
          Install.WantedBy = [ "timers.target" ];
        };
      };

    provides.server.nixos =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        homeDir = config.users.users.repparw.home;
        awSync = pkgs.callPackage ../_packages/aw-sync.nix { };
      in
      {
        # Private UI/API: access with SSH port forwarding, never public ingress.
        environment.systemPackages = [
          pkgs.rsync
          (pkgs.writeShellApplication {
            name = "activitywatch-import";
            runtimeInputs = [
              pkgs.rsync
              pkgs.util-linux
            ];
            text = ''
              umask 077
              host="''${1:-}"
              if [[ ! "$host" =~ ^[a-z0-9-]+$ ]]; then
                echo "activitywatch-import: invalid host name: $host" >&2
                exit 1
              fi
              base_dir="$HOME/.local/share/activitywatch"
              staging_dir="$base_dir/sync-$host.staging"
              sync_dir="$base_dir/sync-$host"
              mkdir -p "$staging_dir" "$sync_dir"
              exec 9>"$base_dir/.import-$host.lock"
              flock 9
              rsync -rt --delete "$staging_dir/" "$sync_dir/"
              ${lib.getExe awSync} --sync-dir "$sync_dir" sync --mode pull
            '';
          })
        ];

        systemd.services.activitywatch = {
          description = "Central ActivityWatch server";
          wantedBy = [ "multi-user.target" ];
          environment = {
            HOME = homeDir;
            XDG_DATA_HOME = "${homeDir}/.local/share";
            XDG_CONFIG_HOME = "${homeDir}/.config";
          };
          serviceConfig = {
            User = "repparw";
            ExecStart = "${lib.getExe pkgs.aw-server-rust} --host 127.0.0.1";
            Restart = "on-failure";
            UMask = "0077";
            LockPersonality = true;
            NoNewPrivileges = true;
            PrivateTmp = true;
            ProtectSystem = "full";
            RestrictNamespaces = true;
            CapabilityBoundingSet = "";
          };
        };
      };
  };

  # Regression guard for the privacy scope above: the sync allowlist may only
  # ever name the personal Firefox web bucket, and no global browser policy
  # may enroll the web extension (personal-profile enrollment only, in
  # gui/browser.nix). Window/AFK buckets must never be added to the allowlist.
  perSystem =
    { pkgs, ... }:
    {
      checks.activitywatch-sync-scope =
        pkgs.runCommand "check-activitywatch-sync-scope"
          {
            nativeBuildInputs = with pkgs; [
              gawk
              gnugrep
            ];
          }
          ''
            aspect=${./activity-tracking.nix}
            browser=${./gui/browser.nix}
            awSyncPkg=${../_packages/aw-sync.nix}

            grep -Fq 'sync --mode push --buckets' "$aspect"
            grep -Fq 'sync --mode pull' "$aspect"
            legacy_sub="sync""-advanced"
            if grep -Fq "$legacy_sub" "$aspect"; then
              echo "obsolete sync subcommand reintroduced" >&2
              exit 1
            fi

            buckets=$(awk '/syncedBuckets = \[/,/^[[:space:]]*\];/' "$aspect")
            printf '%s\n' "$buckets" | grep -Fq 'aw-watcher-web-firefox'
            if printf '%s\n' "$buckets" | grep -Eiq 'window|afk|chrome|helium'; then
              echo "non-Firefox or raw bucket added to sync allowlist" >&2
              exit 1
            fi

            if grep -Fq 'nglaklhklhcoonedhgnpgddginnjdadi' "$browser"; then
              echo "ActivityWatch extension enrolled by global Helium policy" >&2
              exit 1
            fi
            if grep -Eiq 'install_url.*aw-watcher-web|aw-watcher-web.*install_url' "$browser"; then
              echo "ActivityWatch extension enrolled by global browser policy" >&2
              exit 1
            fi
            if awk '/default = commonProfile/{exit} {print}' "$browser" | grep -Fq 'aw-watcher-web'; then
              echo "web extension must not be in the shared Firefox profile base" >&2
              exit 1
            fi
            grep -Fq 'aw-watcher-web' "$browser"

            grep -Fq 'auditable = false' "$awSyncPkg"
            grep -Fq '"--package aw-sync"' "$awSyncPkg"
            grep -Fq '::std::vec::Vec' "$awSyncPkg"

            touch $out
          '';
    };
}
