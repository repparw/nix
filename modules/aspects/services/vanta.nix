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
      storeDirPrefix = lib.removePrefix "/" builtins.storeDir;
      isRuntimeSecretPath =
        path:
        lib.hasPrefix "/" path
        && !(lib.hasPrefix builtins.storeDir path)
        && builtins.match "/+${storeDirPrefix}(/.*)?" path == null
        && !(lib.hasInfix "/../" path)
        && !(lib.hasSuffix "/.." path);

      hasOwnerEmail = cfg.ownerEmail != null && cfg.ownerEmail != "";
      hasOwnerEmailFile = cfg.ownerEmailFile != null && cfg.ownerEmailFile != "";
      hasAgentKeyFile = cfg.agentKeyFile != null && cfg.agentKeyFile != "";

      secretFiles =
        lib.optional hasOwnerEmailFile cfg.ownerEmailFile ++ lib.optional hasAgentKeyFile cfg.agentKeyFile;

      prepareVanta = pkgs.writeShellApplication {
        name = "vanta-prepare";
        runtimeInputs = with pkgs; [
          coreutils
          diffutils
          jq
        ];
        text = ''
          check_only=0
          if [ "$#" -eq 1 ] && [ "$1" = "--check" ]; then
            check_only=1
          elif [ "$#" -ne 0 ]; then
            printf 'vanta-prepare: unexpected arguments\n' >&2
            exit 255
          fi

          state_dir="/var/vanta"
          conf_path="/etc/vanta.conf"
          package_path=${lib.escapeShellArg "${cfg.package}"}
          owner_email=${lib.escapeShellArg (lib.optionalString (cfg.ownerEmail != null) cfg.ownerEmail)}
          owner_email_file=${
            lib.escapeShellArg (lib.optionalString (cfg.ownerEmailFile != null) cfg.ownerEmailFile)
          }
          agent_key_file=${
            lib.escapeShellArg (lib.optionalString (cfg.agentKeyFile != null) cfg.agentKeyFile)
          }
          region=${lib.escapeShellArg (lib.optionalString (cfg.region != null) cfg.region)}

          umask 077

          if [ -n "$owner_email_file" ] && [ ! -r "$owner_email_file" ]; then
            printf 'vanta-prepare: ownerEmailFile is missing or unreadable: %s\n' "$owner_email_file" >&2
            exit 1
          fi

          if [ -z "$agent_key_file" ] || [ ! -r "$agent_key_file" ]; then
            printf 'vanta-prepare: agentKeyFile is missing or unreadable: %s\n' "$agent_key_file" >&2
            exit 1
          fi

          # Read file-backed secrets directly via jq --rawfile so secret contents
          # never enter /nix/store, process argv, or shell variables.
          if [ -n "$owner_email_file" ]; then
            email_jq_args=(--rawfile email_raw "$owner_email_file")
          else
            email_jq_args=(--arg email_raw "$owner_email")
          fi

          if [ "$check_only" -eq 1 ]; then
            if ! jq -n -e \
              --rawfile key_raw "$agent_key_file" \
              "''${email_jq_args[@]}" \
              '
                ($key_raw | gsub("^[[:space:]]+|[[:space:]]+$"; "")) as $key |
                ($email_raw | gsub("^[[:space:]]+|[[:space:]]+$"; "")) as $owner_email |
                ($key | length) > 0 and ($owner_email | length) > 0
              ' >/dev/null; then
              printf 'vanta-prepare: credentials are empty or whitespace-only; skipping\n' >&2
              exit 1
            fi
            exit 0
          fi

          tmp_pkg=""
          tmp_conf=""
          cleanup() {
            if [ -n "$tmp_pkg" ]; then
              rm -f "$tmp_pkg"
            fi
            if [ -n "$tmp_conf" ]; then
              rm -f "$tmp_conf"
            fi
          }
          trap cleanup EXIT

          # Keep runtime updates across restarts; reseed when the pinned package changes.
          install -d -m 0700 -o root -g root "$state_dir"

          if [ ! -f "$state_dir/.package" ] || [ "$(cat "$state_dir/.package")" != "$package_path" ]; then
            cp -f --remove-destination --no-preserve=mode "$package_path"/share/vanta/* "$state_dir/"
            chmod 700 \
              "$state_dir/launcher" \
              "$state_dir/metalauncher" \
              "$state_dir/osqueryd" \
              "$state_dir/osquery-vanta.ext" \
              "$state_dir/vanta-cli"
            chmod 600 "$state_dir/cert.pem"
            chown -R root:root "$state_dir"
            tmp_pkg="$(mktemp "$state_dir/.package.XXXXXX")"
            printf '%s\n' "$package_path" > "$tmp_pkg"
            mv -f "$tmp_pkg" "$state_dir/.package"
            tmp_pkg=""
          fi

          # Render or reconcile /etc/vanta.conf from root-only secret files without
          # exposing secrets in /nix/store or process argv. Preserve runtime fields
          # written by Vanta when AGENT_KEY and OWNER_EMAIL are unchanged.
          nonce="$(date +%s000)"
          tmp_conf="$(mktemp /etc/.vanta.conf.XXXXXX)"

          {
            if [ -f "$conf_path" ] && [ ! -L "$conf_path" ]; then
              cat "$conf_path"
            fi
          } | jq -R -s \
            --rawfile key_raw "$agent_key_file" \
            "''${email_jq_args[@]}" \
            --arg region "$region" \
            --argjson nonce "$nonce" \
            '
              ($key_raw | gsub("^[[:space:]]+|[[:space:]]+$"; "")) as $key |
              ($email_raw | gsub("^[[:space:]]+|[[:space:]]+$"; "")) as $owner_email |
              if ($key | length) == 0 then
                error("vanta-prepare: agentKeyFile is empty")
              elif ($owner_email | length) == 0 then
                error("vanta-prepare: ownerEmail is empty")
              else
                ((fromjson? | if type == "object" then . else {} end) // {}) as $prev |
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
            ' > "$tmp_conf"

          if [ -f "$conf_path" ] && [ ! -L "$conf_path" ] && cmp -s "$tmp_conf" "$conf_path"; then
            rm -f "$tmp_conf"
            tmp_conf=""
            chown root:root "$conf_path"
            chmod 600 "$conf_path"
          else
            mv -f "$tmp_conf" "$conf_path"
            tmp_conf=""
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
          description = ''
            Owner email address registered with Vanta Device Monitor.
            Optional when `ownerEmailFile` is set (mutually exclusive with
            `ownerEmailFile`).
          '';
        };

        ownerEmailFile = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          example = "/run/secrets/vanta-owner-email";
          description = ''
            Runtime path to a root-only file containing the owner email address
            registered with Vanta Device Monitor (for example,
            `config.sops.secrets.<name>.path`). Mutually exclusive with
            `ownerEmail`, and must never point into `/nix/store`.
          '';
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
            assertion = hasOwnerEmail != hasOwnerEmailFile;
            message = "Exactly one of modules.vanta.ownerEmail or modules.vanta.ownerEmailFile must be set when modules.vanta.enable is true.";
          }
          {
            assertion = cfg.ownerEmailFile == null || isRuntimeSecretPath cfg.ownerEmailFile;
            message = "modules.vanta.ownerEmailFile must be an absolute runtime path outside ${builtins.storeDir}; use a root-only runtime path such as sops.secrets.<name>.path.";
          }
          {
            assertion = hasAgentKeyFile;
            message = "modules.vanta.agentKeyFile must point to a root-only runtime secret path; never embed the enrollment key in /nix/store.";
          }
          {
            assertion = cfg.agentKeyFile == null || isRuntimeSecretPath cfg.agentKeyFile;
            message = "modules.vanta.agentKeyFile must be an absolute runtime path outside ${builtins.storeDir}; use a root-only runtime path such as sops.secrets.<name>.path.";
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
            "sops-install-secrets.service"
          ];
          unitConfig = {
            ConditionPathExists = secretFiles;
            ConditionFileNotEmpty = secretFiles;
          };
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
            ExecCondition = "${lib.getExe prepareVanta} --check";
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
