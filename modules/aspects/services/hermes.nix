{
  inputs,
  ...
}:
{
  den.aspects.nixos-services.provides.hermes = {
    service-registry = {
      name = "hermes";
      definition.container = true;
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
        hermesPackages = import ./hermes/_packages.nix { inherit pkgs; };
        hermesNodejs = pkgs.nodejs_24;
        hermesWebappPort = 9120;
        hermesPublicUrl = "https://epsilon.tail7f236c.ts.net";
        # Upstream's flake leaves its install stamp at 0.0.0. Read the
        # package metadata from the pinned source, not the release tag.
        hermesPackageVersion =
          let
            inherit ((lib.importTOML "${inputs.hermes-agent.outPath}/pyproject.toml").project) version;
          in
          if lib.versionAtLeast version "0.23.6" then
            version
          else
            throw "The pinned Hermes source needs a package version >= 0.23.6 for Hermes Mobile";
        hermesOfficialPlugins = pkgs.fetchFromGitHub {
          owner = "NousResearch";
          repo = "hermes-official-plugins";
          rev = "b9edfe2e231aa896917703dc7c968cf51a7ac322";
          hash = "sha256-ZLeG7vCARJj4WED2fgToGDdSEQ38zdMjXG7BaJ1vnAg=";
        };
        hermesMobileConnector = pkgs.runCommand "hermes-mobile-app-connector" { } ''
          mkdir -p "$out"
          cp -r ${hermesOfficialPlugins}/hermes-mobile-app-connector/. "$out"/
        '';
      in
      {
        environment.systemPackages = [
          hermesPackages.crash.ingest
          hermesPackages.package.ingest
        ];
        users.groups.hermes.gid = 345;
        users.users.repparw.extraGroups = [ "hermes" ];

        # sops-nix's `owner` option takes a username, not a number; `uid`
        # is the numeric variant and applies even though no host user has that id.
        sops.secrets."hermes-env" = {
          sopsFile = ../../../secrets/hermes.sops.yaml;
          uid = 327680;
        };

        sops.secrets."hermes-llm-env" = {
          sopsFile = ../../../secrets/hermes.sops.yaml;
          uid = 327680;
          restartUnits = [ "container@hermes.service" ];
        };

        sops.secrets."arr-api-keys" = {
          sopsFile = ../../../secrets + "/${config.networking.hostName}/hermes-arr.sops.yaml";
          uid = 327680 + 345;
        };

        containers.hermes = servicesLib.mkContainer {
          inherit cfg;
          name = "hermes";
          imports = [ inputs.hermes-agent.nixosModules.default ];

          privateUsers = 327680;

          extraFlags = [
            "--drop-capability=CAP_SYS_PTRACE,CAP_SYS_MODULE,CAP_SYS_RAWIO,CAP_MKNOD,CAP_AUDIT_READ,CAP_AUDIT_WRITE,CAP_AUDIT_CONTROL,CAP_LINUX_IMMUTABLE,CAP_SYS_BOOT,CAP_SYS_TIME,CAP_SYS_PACCT,CAP_SYS_NICE,CAP_SYS_RESOURCE,CAP_LEASE,CAP_WAKE_ALARM,CAP_BLOCK_SUSPEND,CAP_BPF,CAP_PERFMON,CAP_MAC_ADMIN,CAP_MAC_OVERRIDE"

            # EXTRA_NSPAWN_FLAGS word-splits; a multi-word flag shatters
            # into positional args and nspawn execs "@debug" as init.
            # One family per flag: --restrict-address-families rejects comma lists.
            "--restrict-address-families=AF_UNIX"
            "--restrict-address-families=AF_INET"
            "--restrict-address-families=AF_INET6"
            "--restrict-address-families=AF_NETLINK"
          ];
          bindMounts = {
            "/var/lib/hermes" = {
              hostPath = "/home/repparw/services/hermes";
              isReadOnly = false;
            };
            "/run/secrets/hermes-env" = {
              hostPath = config.sops.secrets."hermes-env".path;
              isReadOnly = true;
            };
            "/run/secrets/hermes-llm-env" = {
              hostPath = config.sops.secrets."hermes-llm-env".path;
              isReadOnly = true;
            };
            "/run/secrets/arr-api-keys" = {
              hostPath = config.sops.secrets."arr-api-keys".path;
              isReadOnly = true;
            };
          }
          // lib.optionalAttrs config.modules.grafana-alert-triage.enable {
            "/var/lib/hermes/.hermes/alert-triage" = {
              hostPath = "/var/lib/grafana-alert-triage";
              isReadOnly = false;
            };
          };
          extraConfig =
            { pkgs, ... }:
            {
              services.resolved.enable = true;
              # Keep .env as live Hermes state; inject deployment credentials
              # into the processes instead of regenerating the profile file.
              systemd.services = lib.genAttrs [ "hermes-agent" "hermes-backend" ] (_: {
                environment = {
                  HERMES_MANAGED = lib.mkForce "false";
                  AGENT_BROWSER_EXECUTABLE_PATH = "${pkgs.chromium}/bin/chromium";
                };
                serviceConfig.EnvironmentFile = [
                  "/run/secrets/hermes-env"
                  "/run/secrets/hermes-llm-env"
                ];
              });
              # Upstream's activation writes a `.managed` marker, which makes
              # interactive shells refuse config changes. Keep runtime platform
              # toggles editable by removing the marker after upstream writes it.
              system.activationScripts.hermes-agent-setup.text = lib.mkAfter ''
                rm -f /var/lib/hermes/.hermes/.managed
              '';

              services.hermes-agent = {
                enable = true;
                backend = {
                  mode = "serve";
                  host = "127.0.0.1";
                  sessionTokenFile = "/var/lib/hermes/.hermes/desktop-session-token";
                };
                settings = {
                  webapp = {
                    enabled = true;
                    host = config.containers.hermes.localAddress;
                    port = hermesWebappPort;
                    public_url = hermesPublicUrl;
                  };
                  dashboard.trusted_proxies = [ config.containers.hermes.hostAddress ];
                  plugins.enabled = [ "hermes-mobile-app-connector" ];
                };
                extraPlugins = [ hermesMobileConnector ];
                package = pkgs.callPackage ../../_packages/hermes-agent.nix {
                  version = hermesPackageVersion;
                  upstream = inputs.hermes-agent.packages.${pkgs.stdenv.hostPlatform.system}.messaging;
                  # Agent-authored scripts run under HERMES_PYTHON, upstream's
                  # sealed uv2nix venv. The `.messaging` variant excludes
                  # `voice` and parses YAML through ruamel.yaml behind its own
                  # shim without exposing `import yaml`, so cron scripts
                  # importing PyYAML fail with ModuleNotFoundError. Inject it
                  # via extraPythonPackages on the pinned interpreter;
                  # python-dotenv is already a core dependency.
                  extraPythonPackages = ps: [ ps.pyyaml ];
                };
                extraPackages = with pkgs; [
                  agent-browser
                  chromium
                  curl
                  ffmpeg
                  hermesNodejs
                  ripgrep
                  (python313.withPackages (ps: [
                    python313Packages.ddgs
                    python313Packages.pyyaml
                    python313Packages.python-dotenv
                  ]))
                ];
              };

              networking.firewall.extraCommands = ''
                iptables -w -A nixos-fw -s ${config.containers.hermes.hostAddress} -p tcp --dport ${toString hermesWebappPort} -j nixos-fw-accept
              '';

              users.users.hermes.uid = 345;
              users.groups.hermes.gid = 345;
            };
        };

        # systemd.nspawn's [Exec] has no MemoryMax/TasksMax keys.
        systemd.services."container@hermes".serviceConfig = {
          MemoryMax = "2G";
          TasksMax = 512;
        };

        # services.tailscale.serve uses set-config --all, whose Services-only
        # format ignores the node-level HTTPS route needed here. Apply the
        # node-level route with the CLI; it stays tailnet-only and persists
        # in tailscaled state. tailscaled notifies systemd readiness before
        # its backend has a Self node, so wait for the backend to be running
        # before applying the route.
        systemd.services.tailscale-serve-hermes-webapp = {
          description = "Serve the Hermes Webapp on the tailnet with Tailscale Serve";
          wantedBy = [ "multi-user.target" ];
          wants = [ "tailscaled.service" ];
          after = [ "tailscaled.service" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            TimeoutStartSec = "180s";
            ExecStart = pkgs.writeShellScript "tailscale-serve-hermes-webapp" ''
              set -euo pipefail
              attempts=0
              while true; do
                attempts=$((attempts + 1))
                if ${pkgs.tailscale}/bin/tailscale status --json 2>/dev/null \
                  | ${pkgs.jq}/bin/jq -e '.BackendState == "Running" and .Self != null' >/dev/null 2>&1; then
                  if ${pkgs.tailscale}/bin/tailscale serve --bg --yes --https=443 http://${config.containers.hermes.localAddress}:${toString hermesWebappPort}; then
                    exit 0
                  fi
                fi
                if [ "$attempts" -ge 60 ]; then
                  echo "tailscale-serve-hermes-webapp: tailscaled did not become ready" >&2
                  exit 1
                fi
                ${pkgs.coreutils}/bin/sleep 2
              done
            '';
          };
        };

        networking.nftables.tables.hermes-monitor = {
          family = "inet";
          content = ''
            chain forward {
              type filter hook forward priority filter; policy accept;

              ip saddr ${config.containers.hermes.localAddress} ip daddr ${config.containers.hermes.hostAddress} meta l4proto { tcp, udp } th dport 53 counter accept
              ip saddr ${config.containers.hermes.localAddress} ip daddr { ${config.modules.services.hostAddresses.alpha}, ${config.modules.services.hostAddresses.pi} } counter accept

              ip saddr ${config.containers.hermes.localAddress} ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 127.0.0.0/8 } counter log prefix "hermes-egress-block: " drop

              ip saddr ${config.containers.hermes.localAddress} ct state new counter log prefix "hermes-egress-new: " accept
            }
          '';
        };
      };
  };
}
