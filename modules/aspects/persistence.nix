{ inputs, ... }:
let
  schemaModule =
    { lib, ... }:
    let
      directoryType = lib.types.coercedTo lib.types.str (directory: { inherit directory; }) (
        lib.types.submodule {
          options = {
            directory = lib.mkOption {
              type = lib.types.str;
              description = "Absolute path of the directory to persist.";
            };
            user = lib.mkOption {
              type = lib.types.str;
              default = "root";
              description = "Owner user when creating the persisted directory.";
            };
            group = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = "root";
              description = "Owner group when creating the persisted directory.";
            };
            mode = lib.mkOption {
              type = lib.types.str;
              default = "0755";
              description = "Permissions mode when creating the persisted directory.";
            };
          };
        }
      );
      fileType = lib.types.coercedTo lib.types.str (file: { inherit file; }) (
        lib.types.submodule {
          options = {
            file = lib.mkOption {
              type = lib.types.str;
              description = "Absolute path of the file to persist.";
            };
            method = lib.mkOption {
              type = lib.types.enum [
                "auto"
                "symlink"
              ];
              default = "auto";
              description = "Linking method passed to impermanence.";
            };
            parentDirectory = lib.mkOption {
              type = lib.types.nullOr (
                lib.types.submodule {
                  options = {
                    user = lib.mkOption {
                      type = lib.types.str;
                      default = "root";
                    };
                    group = lib.mkOption {
                      type = lib.types.nullOr lib.types.str;
                      default = "root";
                    };
                    mode = lib.mkOption {
                      type = lib.types.str;
                      default = "0755";
                    };
                  };
                }
              );
              default = null;
              description = "Optional permissions for the parent directory of the persisted file.";
            };
          };
        }
      );
    in
    {
      key = "modules/aspects/persistence.nix#schema";

      options.modules.persistence = {
        directories = lib.mkOption {
          type = lib.types.listOf directoryType;
          default = [ ];
          description = "Directories declared by aspects or hosts to persist when host persistence is enabled.";
        };
        files = lib.mkOption {
          type = lib.types.listOf fileType;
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
        randomSeed = "/var/lib/systemd/random-seed";
        persistSeed =
          cfg.enable
          && cfg.persistRandomSeed
          && config.fileSystems."/".device != config.fileSystems."/persist".device;
        toImpermanenceFile =
          entry:
          {
            inherit (entry) file method;
          }
          // lib.optionalAttrs (entry.parentDirectory != null) {
            inherit (entry) parentDirectory;
          };
        persistence = config.environment.persistence."/persist";
        directories = map (entry: entry.directory) persistence.directories;
        files = map (entry: entry.file) persistence.files;
        invalidPaths = lib.filter (path: path == "/" || path != toString (/. + path)) (
          directories ++ files
        );
        coveredByDirectory = path: lib.any (dir: path == dir || lib.hasPrefix "${dir}/" path) directories;
        coveredFiles = lib.filter coveredByDirectory files;
        duplicatePaths =
          paths:
          lib.attrNames (
            lib.filterAttrs (_: entries: builtins.length entries > 1) (lib.groupBy lib.id paths)
          );
        duplicateDirs = duplicatePaths directories;
        duplicateFiles = duplicatePaths files;
      in
      {
        # `key` in schemaModule deduplicates against the fleet-wide
        # den.aspects.persistence._.schema include in defaults.
        imports = [
          schemaModule
          (inputs.impermanence + "/nixos.nix")
        ];

        options.modules.persistence.enable = lib.mkEnableOption "the prepared host persistence mounts";
        options.modules.persistence.mutableAccounts = lib.mkEnableOption "whole-/etc persistence for mutable account files";
        options.modules.persistence.persistRandomSeed = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Whether to persist /var/lib/systemd/random-seed when root and /persist are on separate filesystems.";
        };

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
            {
              assertion = invalidPaths == [ ];
              message = "Persistence requires canonical absolute paths below /: ${lib.concatStringsSep ", " invalidPaths}";
            }
            {
              assertion = coveredFiles == [ ];
              message = "Persisted files conflict with persisted directories: ${lib.concatStringsSep ", " coveredFiles}";
            }
            {
              assertion =
                !cfg.enable || persistSeed || !(lib.elem randomSeed files || coveredByDirectory randomSeed);
              message = "Cannot persist ${randomSeed} when random seed persistence is disabled.";
            }
            {
              assertion = duplicateDirs == [ ];
              message = "Duplicate persisted directories declared: ${lib.concatStringsSep ", " duplicateDirs}";
            }
            {
              assertion = duplicateFiles == [ ];
              message = "Duplicate persisted files declared: ${lib.concatStringsSep ", " duplicateFiles}";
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
                directory = "/var/lib/tailscale";
                mode = "0700";
              }
            ]
            ++ lib.optional (!cfg.mutableAccounts) {
              directory = "/etc/sops/age";
              mode = "0700";
            }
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
              ++ lib.optional persistSeed {
                file = randomSeed;
                method = "symlink";
              }
              ++ map toImpermanenceFile cfg.files;
          };

          sops.age.keyFile = lib.mkIf cfg.enable "/persist/etc/sops/age/keys.txt";
          fileSystems."/".neededForBoot = lib.mkIf cfg.enable true;
          boot.initrd.systemd.services.check-persistence-state = lib.mkIf cfg.enable {
            requiredBy = [ "initrd-nixos-activation.service" ];
            before = [ "initrd-nixos-activation.service" ];
            after = [ "sysroot-persist.mount" ];
            requires = [ "sysroot-persist.mount" ];
            unitConfig.DefaultDependencies = false;
            serviceConfig.Type = "oneshot";
            script = ''
              key=/sysroot/persist/etc/sops/age/keys.txt
              if ! test -s "$key" || ! test "$(${pkgs.coreutils}/bin/stat -c %u:%g:%a "$key")" = 0:0:600; then
                echo 'Missing or unsafe persistent SOPS identity; refusing activation.' >&2
                exit 1
              fi
              if ! test -s /sysroot/persist/etc/machine-id \
                || ! test -s /sysroot/persist/etc/ssh/ssh_host_mldsa44_ed25519_key \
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
