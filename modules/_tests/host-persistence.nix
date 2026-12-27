{
  inputs,
  lib,
  pkgs,
}:
let
  require =
    case: condition: message:
    lib.assertMsg condition "${case}: ${message}";
  hosts = inputs.self.nixosConfigurations;
  epsilon = hosts.epsilon.config;
  pi = hosts.pi.config;
  sameFs =
    (hosts.pi.extendModules {
      modules = [
        { fileSystems."/".device = lib.mkForce pi.fileSystems."/persist".device; }
      ];
    }).config;
  extraDir = "/var/lib/persistence-schema-dir";
  extraFile = {
    file = "/var/lib/persistence-schema-test";
    method = "symlink";
  };
  withExtra =
    (hosts.pi.extendModules {
      modules = [
        {
          modules.persistence.persistRandomSeed = false;
          modules.persistence.directories = [ extraDir ];
          modules.persistence.files = [ extraFile ];
        }
      ];
    }).config;
  invalidPersistence =
    (hosts.epsilon.extendModules {
      modules = [
        {
          fileSystems."/persist".neededForBoot = lib.mkForce false;
          modules.persistence.enable = true;
          modules.persistence.mutableAccounts = lib.mkForce false;
          modules.persistence.directories = [
            "/var/lib/fleet-unit-state"
            "/var//lib/test"
          ];
          modules.persistence.files = [
            "/etc/ssh/persistence-schema-test"
            "/var/lib/nixos"
            "/var/lib/./systemd/random-seed"
            "/var/lib/systemd/random-seed"
          ];
          modules.persistence.persistRandomSeed = false;
        }
      ];
    }).config;
  persistenceErrors = map (a: a.message) (lib.filter (a: !a.assertion) invalidPersistence.assertions);
  rejects = path: lib.any (lib.hasInfix path) persistenceErrors;
in
assert require "epsilon without boot-ready persistence"
  (lib.any (lib.hasPrefix "Host persistence requires") persistenceErrors)
  "expected an assertion about persistence boot readiness";
assert require "epsilon without mutable accounts"
  (lib.any (lib.hasPrefix "Mutable passwords require") persistenceErrors)
  "expected an assertion about mutable passwords";
assert require "pi with root and persistence on the same filesystem" (
  sameFs.environment.persistence."/persist".files == [ ]
) "persistence must declare no file entries";
assert require "pi without random seed" (
  map (entry: { inherit (entry) file method; }) withExtra.environment.persistence."/persist".files
  == [ extraFile ]
  && lib.any (
    mount: mount.where == extraDir && mount.what == "/persist${extraDir}"
  ) withExtra.systemd.mounts
  && lib.all (a: a.assertion) withExtra.assertions
) "aspect-declared files and directories must persist when the random seed is disabled";
assert require "epsilon with duplicate persisted directory"
  (lib.any (lib.hasPrefix "Duplicate persisted directories declared:") persistenceErrors)
  "duplicate persisted directories must fail assertions";
assert require "epsilon" (rejects "/etc/ssh/persistence-schema-test")
  "files beneath persisted directories must fail";
assert require "epsilon" (rejects "/var/lib/nixos") "a directory cannot also be a file";
assert require "epsilon" (rejects "/var/lib/./systemd/random-seed") "file paths must be canonical";
assert require "epsilon" (rejects "/var//lib/test") "directory paths must be canonical";
assert require "epsilon" (rejects "/var/lib/systemd/random-seed")
  "a disabled seed cannot be added explicitly";
assert require "services-backup hosts" (lib.all
  (
    host:
    lib.any (
      entry:
      entry.directory == "/var/lib/services-backup"
      && entry.mode == "0700"
      && entry.user == "root"
      && entry.group == "root"
    ) host.environment.persistence."/persist".directories
    && lib.any (
      mount: mount.where == "/var/lib/services-backup" && mount.what == "/persist/var/lib/services-backup"
    ) host.systemd.mounts
  )
  [
    epsilon
    pi
  ]
) "/var/lib/services-backup must be persisted off tmpfs with mode 0700";
pkgs.runCommandLocal "check-host-persistence" { } "touch $out"
