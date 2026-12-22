{
  inputs,
  lib,
  ...
}:
{
  perSystem =
    { system, ... }:
    {
      packages = lib.optionalAttrs (system == "x86_64-linux") {
        inherit (inputs.self.nixosConfigurations.alpha.pkgs) vanta-agent;
      };
    };

  den.aspects.nixos-services.provides.vanta.nixos =
    {
      config,
      lib,
      options,
      pkgs,
      ...
    }:
    let
      cfg = config.modules.vanta;
      conf = "/etc/vanta.conf";
      state = "/var/vanta";
    in
    {
      options.modules.vanta = {
        enable = lib.mkEnableOption "Vanta Device Monitor compliance agent";

        package = lib.mkPackageOption pkgs "vanta-agent" { };
      };

      config = lib.mkIf cfg.enable {
        assertions = [
          {
            assertion = pkgs.stdenv.hostPlatform.system == "x86_64-linux";
            message = "modules.vanta only supports x86_64-linux (Vanta only publishes an amd64 .deb).";
          }
        ];

        environment = {
          systemPackages = [ cfg.package ];
        }
        // lib.optionalAttrs (options ? environment.persistence) {
          persistence."/persist" = {
            files = lib.optional (!config.modules.persistence.mutableAccounts) conf;
            directories = [
              {
                directory = state;
                mode = "0700";
              }
            ];
          };
        };

        # Vanta downloads updated osqueryd binaries into /var/vanta at runtime.
        programs.nix-ld.enable = true;

        systemd.tmpfiles.rules = [ "d ${state} 0700 root root -" ];

        systemd.services.vanta = {
          description = "Vanta Device Monitor compliance agent";
          wantedBy = [ "multi-user.target" ];
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          unitConfig = {
            ConditionFileNotEmpty = conf;
            ConditionPathIsSymbolicLink = "!${conf}";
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
          # Preserve self-updates until the pinned package changes.
          preStart = ''
            umask 077
            package=${lib.escapeShellArg "${cfg.package}"}
            if [ ! -f .package ] || [ "$(cat .package)" != "$package" ]; then
              cp -f --remove-destination --no-preserve=mode "$package"/share/vanta/* .
              chmod 700 launcher metalauncher osqueryd osquery-vanta.ext vanta-cli
              chmod 600 cert.pem
              chown -R root:root .
              marker=$(mktemp .package.XXXXXX)
              printf '%s\n' "$package" > "$marker"
              mv -f "$marker" .package
            fi
          '';
          serviceConfig = {
            Type = "simple";
            WorkingDirectory = state;
            # An empty enrollment template can stay in place until onboarding.
            ExecCondition = lib.getExe (
              pkgs.writeShellApplication {
                name = "vanta-configured";
                runtimeInputs = [
                  pkgs.coreutils
                  pkgs.jq
                ];
                text = ''
                  chown root:root ${conf}
                  chmod 0600 ${conf}
                  jq -e 'all(.AGENT_KEY, .OWNER_EMAIL; type == "string" and test("[^[:space:]]"))' ${conf} >/dev/null
                '';
              }
            );
            ExecStart = "${state}/metalauncher";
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
