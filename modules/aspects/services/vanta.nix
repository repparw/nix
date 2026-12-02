{
  den,
  inputs,
  lib,
  ...
}:
{
  perSystem =
    { system, ... }:
    let
      unfreePkgs = import inputs.nixpkgs {
        inherit system;
        config.allowUnfreePredicate = pkg: lib.getName pkg == "vanta-agent";
      };
    in
    {
      packages = lib.optionalAttrs (system == "x86_64-linux") {
        vanta-agent = unfreePkgs.callPackage ../../_packages/vanta-agent.nix { };
      };
    };

  den.aspects.nixos-services.provides.vanta.nixos =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.modules.vanta;

      prepareVanta = pkgs.writeShellApplication {
        name = "vanta-prepare";
        runtimeInputs = with pkgs; [
          coreutils
          diffutils
          jq
        ];
        text = ''
          default_package=${lib.escapeShellArg "${cfg.package}"}
          default_owner_email=${
            lib.escapeShellArg (lib.optionalString (cfg.ownerEmail != null) cfg.ownerEmail)
          }
          default_agent_key_file=${
            lib.escapeShellArg (lib.optionalString (cfg.agentKeyFile != null) cfg.agentKeyFile)
          }
          default_region=${lib.escapeShellArg (lib.optionalString (cfg.region != null) cfg.region)}

          state_dir="''${VANTA_STATE_DIR:-/var/vanta}"
          conf_path="''${VANTA_CONF_PATH:-/etc/vanta.conf}"
          package_path="''${VANTA_PACKAGE:-$default_package}"
          owner_email="''${VANTA_OWNER_EMAIL:-$default_owner_email}"
          agent_key_file="''${VANTA_AGENT_KEY_FILE:-$default_agent_key_file}"
          region="''${VANTA_REGION:-$default_region}"

          umask 077

          if [ -z "$owner_email" ]; then
            printf 'vanta-prepare: ownerEmail must not be empty\n' >&2
            exit 1
          fi

          if [ -z "$agent_key_file" ] || [ ! -r "$agent_key_file" ]; then
            printf 'vanta-prepare: agentKeyFile is missing or unreadable: %s\n' "$agent_key_file" >&2
            exit 1
          fi

          # Keep runtime updates across restarts; reseed when the pinned package changes.
          install -d -m 0700 "$state_dir"
          if [ "$(id -u)" -eq 0 ]; then
            chown root:root "$state_dir"
          fi

          if [ ! -f "$state_dir/.package" ] || [ "$(cat "$state_dir/.package")" != "$package_path" ]; then
            cp -f --remove-destination --no-preserve=mode "$package_path"/share/vanta/* "$state_dir/"
            chmod 700 \
              "$state_dir/launcher" \
              "$state_dir/metalauncher" \
              "$state_dir/osqueryd" \
              "$state_dir/osquery-vanta.ext" \
              "$state_dir/vanta-cli"
            chmod 600 "$state_dir/cert.pem"
            if [ "$(id -u)" -eq 0 ]; then
              chown -R root:root "$state_dir"
            fi
            printf '%s\n' "$package_path" > "$state_dir/.package"
            chmod 600 "$state_dir/.package"
          fi

          # Render or reconcile /etc/vanta.conf from the root-only agentKeyFile without
          # exposing the key in /nix/store or process argv. Preserve runtime fields
          # written by Vanta when AGENT_KEY and OWNER_EMAIL are unchanged.
          nonce="$(date +%s000)"
          conf_dir="$(dirname "$conf_path")"
          tmp_conf="$(mktemp "$conf_dir/.vanta.conf.XXXXXX")"
          trap 'rm -f "$tmp_conf"' EXIT

          if [ -f "$conf_path" ] && jq -e 'type == "object"' "$conf_path" >/dev/null 2>&1; then
            exec 3<"$conf_path"
          else
            exec 3<<<'{}'
          fi

          jq \
            --rawfile key_raw "$agent_key_file" \
            --arg owner_email "$owner_email" \
            --arg region "$region" \
            --argjson nonce "$nonce" \
            '
              ($key_raw | gsub("^[[:space:]]+|[[:space:]]+$"; "")) as $key |
              if ($key | length) == 0 then
                error("vanta-prepare: agentKeyFile is empty")
              else
                . as $prev |
                (($prev.AGENT_KEY // "") != $key or ($prev.OWNER_EMAIL // "") != $owner_email) as $identity_changed |
                $prev
                + {
                    AGENT_KEY: $key,
                    OWNER_EMAIL: $owner_email,
                  }
                + (if $region != "" then { REGION: $region } else {} end)
                + (if $identity_changed then
                     {
                       NEEDS_OWNER: true,
                       ACTIVATION_REQUESTED_NONCE: $nonce,
                     }
                   else
                     {}
                   end)
              end
            ' <&3 > "$tmp_conf"
          exec 3<&-

          chmod 600 "$tmp_conf"
          if [ "$(id -u)" -eq 0 ]; then
            chown root:root "$tmp_conf"
          fi

          if [ -f "$conf_path" ] && cmp -s "$tmp_conf" "$conf_path"; then
            rm -f "$tmp_conf"
            chmod 600 "$conf_path"
            if [ "$(id -u)" -eq 0 ]; then
              chown root:root "$conf_path"
            fi
          else
            mv -f "$tmp_conf" "$conf_path"
          fi
          trap - EXIT
        '';
      };
    in
    {
      options.modules.vanta = {
        enable = lib.mkEnableOption "Vanta Device Monitor compliance agent";

        package = lib.mkOption {
          type = lib.types.package;
          default = pkgs.callPackage ../../_packages/vanta-agent.nix { };
          defaultText = lib.literalExpression "pkgs.callPackage ../../_packages/vanta-agent.nix { }";
          description = "Vanta Device Monitor package extracted from the vendor amd64 .deb.";
        };

        ownerEmail = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "user@example.com";
          description = "Owner email address registered with Vanta Device Monitor.";
        };

        agentKeyFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "/run/secrets/vanta-agent-key";
          description = ''
            Runtime path to a root-only file containing the Vanta per-domain
            enrollment secret key (for example, `config.sops.secrets.<name>.path`).
            Never place the enrollment key in the Nix store.
          '';
        };

        region = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "us";
          description = ''
            Optional Vanta API region written to `/etc/vanta.conf` (for example,
            `"us"`, `"eu"`, or `"aus"`). Leave `null` to omit `REGION` and use
            Vanta's default region.
          '';
        };
      };

      config = lib.mkIf cfg.enable {
        assertions = [
          {
            assertion = pkgs.stdenv.hostPlatform.system == "x86_64-linux";
            message = "modules.vanta only supports x86_64-linux (Vanta only publishes an amd64 .deb).";
          }
          {
            assertion = cfg.ownerEmail != null && cfg.ownerEmail != "";
            message = "modules.vanta.ownerEmail must be set when modules.vanta.enable is true.";
          }
          {
            assertion = cfg.agentKeyFile != null && cfg.agentKeyFile != "";
            message = "modules.vanta.agentKeyFile must point to a root-only runtime secret path; never embed the enrollment key in /nix/store.";
          }
          {
            assertion = cfg.agentKeyFile == null || !(lib.hasPrefix builtins.storeDir cfg.agentKeyFile);
            message = "modules.vanta.agentKeyFile must not point into ${builtins.storeDir}; use a root-only runtime path such as sops.secrets.<name>.path.";
          }
        ];

        environment.systemPackages = [ cfg.package ];

        # Vanta downloads updated osqueryd binaries into /var/vanta at runtime.
        programs.nix-ld.enable = true;

        systemd.tmpfiles.rules = [ "d /var/vanta 0700 root root -" ];

        systemd.services.vanta = {
          description = "Vanta Device Monitor compliance agent";
          wantedBy = [ "multi-user.target" ];
          wants = [ "network-online.target" ];
          after = [
            "network-online.target"
            "sops-nix.service"
          ];
          path = with pkgs; [
            coreutils
            procps
            util-linux
            systemd
          ];
          environment = {
            NIX_LD = "${pkgs.stdenv.cc.bintools.dynamicLinker}";
            NIX_LD_LIBRARY_PATH = lib.makeLibraryPath [ pkgs.glibc ];
            SSL_CERT_FILE = "/etc/ssl/certs/ca-certificates.crt";
          };
          serviceConfig = {
            Type = "simple";
            WorkingDirectory = "/var/vanta";
            ExecStartPre = lib.getExe prepareVanta;
            ExecStart = "/var/vanta/metalauncher";
            Restart = "on-failure";
            RestartSec = 5;
            KillMode = "control-group";
            KillSignal = "SIGTERM";
            TimeoutStartSec = 0;
          };
        };
      };
    };
}
