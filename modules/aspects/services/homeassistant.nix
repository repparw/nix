{
  ...
}:
{
  den.aspects.nixos-services.provides.homeassistant =
    { ... }:
    {
      service-registry = {
        name = "homeassistant";
        definition = {
          hostname = "home";
          container = true;
          port = 8123;
          auth = "bypass";
          monitor = true;
          # Cloudflare Tunnel serves this public URL on the remote edge.
          probePublicRoute = true;
        };
      };

      nixos =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        let
          cfg = config.modules.services;
          servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
          hassPort = 8123;
          presenceSource = ../../_services/lan-presence;
          presenceDir = "/var/lib/lan-presence";
          hassGid = toString config.containers.homeassistant.config.users.groups.hass.gid;
        in
        {
          networking.firewall.interfaces.eth0.allowedTCPPorts = [ hassPort ];
          systemd.tmpfiles.rules = [ "d ${presenceDir} 0750 root ${hassGid} -" ];
          systemd.timers.lan-presence = {
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnBootSec = "30s";
              OnUnitActiveSec = "30s";
              AccuracySec = "1s";
            };
          };
          systemd.services.lan-presence = {
            after = [
              "network-online.target"
              "systemd-tmpfiles-setup.service"
            ];
            wants = [ "network-online.target" ];
            path = [
              pkgs.iproute2
              pkgs.arp-scan
            ];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${pkgs.python3}/bin/python3 ${presenceSource}/scan.py";
              TimeoutStartSec = "60s";
              Group = hassGid;
              UMask = "0027";
              CapabilityBoundingSet = [ "CAP_NET_RAW" ];
              NoNewPrivileges = true;
              ProtectSystem = "strict";
              ProtectHome = true;
              ReadWritePaths = [ presenceDir ];
            };
          };
          containers.homeassistant = servicesLib.mkContainer {
            inherit cfg;
            name = "homeassistant";
            forwardPorts = [
              {
                containerPort = hassPort;
                hostPort = hassPort;
                protocol = "tcp";
              }
            ];
            bindMounts."/var/lib/hass" = {
              hostPath = "/home/repparw/services/hass";
              isReadOnly = false;
            };
            bindMounts.${presenceDir} = {
              hostPath = presenceDir;
              isReadOnly = true;
            };
            extraConfig =
              { pkgs, ... }:
              let
                lanPresence = pkgs.buildHomeAssistantComponent {
                  owner = "repparw";
                  domain = "lan_presence";
                  version = "1.0.0";
                  src = presenceSource;
                };
                visitorPython = pkgs.python3.withPackages (ps: [
                  ps.aiohttp
                  ps.pyjwt
                  ps.requests
                ]);
                # Keep the client package custom because it is not present in
                # the pinned nixpkgs. Upstream v5.40.0 includes the stale
                # smart_network history fix used by the AX23 v2 presence test.
                tplinkrouterc6u-custom =
                  pkgs.home-assistant.python3Packages.callPackage ../../_packages/tplinkrouterc6u.nix
                    { };
              in
              {
                # The nspawn unit PATH omits system packages, so the
                # ssh binary must be added to the service path explicitly.
                systemd.services.home-assistant.path = [ pkgs.openssh ];
                # Materialize previously Nix-managed Marketplace components
                # before nixpkgs' preStart removes /nix/store symlinks so the
                # cutover deploy keeps auth_oidc and adaptive_lighting intact
                # and writable for future Marketplace updates.
                systemd.services.home-assistant.preStart = lib.mkBefore ''
                  for component in auth_oidc adaptive_lighting; do
                    path="/var/lib/hass/custom_components/$component"
                    if [ -L "$path" ] && [[ "$(readlink "$path")" == /nix/store/* ]]; then
                      target="$(readlink -f "$path")"
                      if [ -d "$target" ]; then
                        tmp="$(mktemp -d "/var/lib/hass/custom_components/.$component.XXXXXX")"
                        if cp -rL --no-preserve=ownership "$target/." "$tmp/" && chmod -R u+w "$tmp"; then
                          rm "$path"
                          mv "$tmp" "$path"
                        else
                          rm -rf "$tmp"
                          exit 1
                        fi
                      fi
                    fi
                  done
                '';
                environment.etc."lan-presence/visitor".source = pkgs.writeShellScript "lan-presence-visitor" ''
                  exec ${visitorPython}/bin/python3 ${presenceSource}/tplink_visitors.py "$@"
                '';

                services.home-assistant = {
                  enable = true;
                  configDir = "/var/lib/hass";
                  extraComponents = [
                    "default_config"
                    "wake_on_lan"
                    "google_assistant"
                    "met"
                    "radio_browser"
                    "google_translate"
                    "tuya"
                    "webostv"
                    "wled"
                    "workday"
                    "google_drive"
                  ];
                  # Keep third-party Marketplace-managed components (auth_oidc,
                  # adaptive_lighting) in live /var/lib/hass/custom_components
                  # state instead of Nix symlinks: Marketplace replaces symlinks
                  # with real directories on update, which makes nixpkgs'
                  # preStart `ln -fns` fail on the next restart. Their Python
                  # runtime dependencies still live in extraPackages because
                  # NixOS wraps hass with --skip-pip.
                  customComponents = [
                    lanPresence
                    # Device_tracker presence from the router; replaces the
                    # HACS-managed install tested live. The config entry
                    # (credentials, 60 s polling, 300 s offline timeout)
                    # stays in the host storage.
                    (pkgs.callPackage ../../_packages/tplink-router-ha.nix {
                      tplinkrouterc6u = tplinkrouterc6u-custom;
                    })
                  ];
                  extraPackages =
                    ps:
                    with ps;
                    [
                      aiogithubapi # hacs
                      aiofiles
                      jinja2
                      joserfc # auth_oidc
                      anthropic
                      litellm
                      pyyaml # ai_automation_suggester
                      pkgs.openssh
                    ]
                    ++ [
                      tplinkrouterc6u-custom # tplink_router
                    ];
                };
                networking.firewall.allowedTCPPorts = [ 8123 ];
              };
          };
        };
    };
}
