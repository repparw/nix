{ inputs, ... }:
let
  schemaModule =
    { lib, ... }:
    {
      options.modules.persistence = {
        directories = lib.mkOption {
          type = lib.types.listOf (lib.types.either lib.types.str (lib.types.attrsOf lib.types.anything));
          default = [ ];
          description = "Directories declared by aspects or hosts to persist when host persistence is enabled.";
        };
        files = lib.mkOption {
          type = lib.types.listOf (lib.types.either lib.types.str (lib.types.attrsOf lib.types.anything));
          default = [ ];
          description = "Files declared by aspects or hosts to persist when host persistence is enabled.";
        };
      };
    };
in
{
  flake-file.inputs.impermanence = {
    url = "github:nix-community/impermanence";
    flake = false;
  };

  den.aspects.persistence = {
    provides.schema.nixos = schemaModule;

    nixos =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        cfg = config.modules.persistence;
        separateFilesystems =
          cfg.enable && config.fileSystems."/".device != config.fileSystems."/persist".device;
      in
      {
        # schemaModule is applied fleet-wide via den.aspects.persistence._.schema
        # in defaults; importing it here too would redeclare its options.
        # Direct consumers of this aspect outside den must import
        # provides.schema.nixos themselves.
        imports = [
          (inputs.impermanence + "/nixos.nix")
        ];

        options.modules.persistence.enable = lib.mkEnableOption "the prepared host persistence mounts";
        options.modules.persistence.mutableAccounts = lib.mkEnableOption "whole-/etc persistence for mutable account files";

        config = {
          assertions = [
            {
              assertion = !cfg.enable || (config.fileSystems."/persist".neededForBoot or false);
              message = "Host persistence requires a migrated /persist filesystem with neededForBoot = true; see docs/runbooks/host-persistence.md.";
            }
            {
              assertion = !cfg.enable || !config.users.mutableUsers || cfg.mutableAccounts;
              message = "Mutable passwords require modules.persistence.mutableAccounts = true, which retains all of /etc. Review this explicit tradeoff before enabling persistence.";
            }
          ];

          environment.persistence."/persist" = {
            enable = cfg.enable;
            hideMounts = true;
            directories = [
              # passwd/PAM and NixOS atomically replace account files. Individual
              # shadow binds/symlinks do not survive those updates (upstream #120).
              # Keep the directory for the first migration, before user activation.
              (if cfg.mutableAccounts then "/etc" else "/etc/ssh")
              "/var/lib/nixos"
              "/var/lib/nixos-containers"
              "/var/lib/systemd/timers"
              {
                directory = "/root";
                mode = "0700";
              }
              {
                directory = "/var/lib/fail2ban";
                mode = "0750";
              }
              {
                directory = "/var/lib/host-recovery";
                mode = "0700";
              }
              {
                directory = "/var/lib/tailscale";
                mode = "0700";
              }
            ]
            ++ lib.optionals config.services.timesyncd.enable [
              {
                directory = "/var/lib/systemd/timesync";
                user = "systemd-timesync";
                group = "systemd-timesync";
              }
            ]
            ++ lib.optionals config.services.traefik.enable [
              {
                directory = "/var/lib/traefik";
                user = "traefik";
                group = config.users.users.traefik.group;
                mode = "0700";
              }
            ]
            ++ cfg.directories;
            files =
              lib.optional (!cfg.mutableAccounts) "/etc/machine-id"
              ++ lib.optional separateFilesystems {
                file = "/var/lib/systemd/random-seed";
                method = "symlink";
              }
              ++ cfg.files;
          };

          sops.age.sshKeyPaths = lib.mkIf cfg.enable (
            lib.mkForce [ "/persist/etc/ssh/ssh_host_ed25519_key" ]
          );
          fileSystems."/".neededForBoot = lib.mkIf cfg.enable true;
          boot.initrd.systemd.services.check-persistence-state = lib.mkIf cfg.enable {
            requiredBy = [ "initrd-nixos-activation.service" ];
            before = [ "initrd-nixos-activation.service" ];
            after = [ "sysroot-persist.mount" ];
            requires = [ "sysroot-persist.mount" ];
            unitConfig.DefaultDependencies = false;
            serviceConfig.Type = "oneshot";
            script = ''
              if ! test -s /sysroot/persist/etc/machine-id \
                || ! test -s /sysroot/persist/etc/ssh/ssh_host_ed25519_key \
                || ! test -d /sysroot/persist/var/lib/nixos \
                || ! test -f /sysroot/persist/.host-persistence-ready \
                || ! test "$(${pkgs.coreutils}/bin/cat /sysroot/persist/.host-persistence-ready)" = ${lib.escapeShellArg config.networking.hostName} \
                ${lib.optionalString cfg.mutableAccounts "|| ! test -s /sysroot/persist/etc/shadow"}; then
                echo 'Persistence state is not prepared for this host; refusing activation.' >&2
                exit 1
              fi
            '';
          };
          boot.initrd.systemd.services.initrd-nixos-activation = lib.mkIf cfg.enable {
            requires = [
              "sysroot-var-lib-nixos.mount"
            ]
            ++ lib.optional cfg.mutableAccounts "sysroot-etc.mount";
            after = [ "sysroot-var-lib-nixos.mount" ] ++ lib.optional cfg.mutableAccounts "sysroot-etc.mount";
          };
        };
      };
  };
}
