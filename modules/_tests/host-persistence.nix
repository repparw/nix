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
  pi = hosts.pi.config;
  unprepared =
    (hosts.epsilon.extendModules {
      modules = [
        {
          modules.persistence.enable = true;
          modules.persistence.mutableAccounts = lib.mkForce false;
        }
        { fileSystems."/persist".neededForBoot = lib.mkForce false; }
      ];
    }).config;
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
          modules.persistence.directories = [
            "/var/lib/fleet-unit-state"
            "/var//lib/test"
          ];
          modules.persistence.files = [
            "/etc/persistence-schema-test"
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
assert require "epsilon without boot-ready persistence" (lib.any (
  assertion: !assertion.assertion && lib.hasPrefix "Host persistence requires" assertion.message
) unprepared.assertions) "expected an assertion about persistence boot readiness";
assert require "epsilon without mutable accounts" (lib.any (
  assertion: !assertion.assertion && lib.hasPrefix "Mutable passwords require" assertion.message
) unprepared.assertions) "expected an assertion about mutable passwords";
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
assert require "epsilon" (rejects "/etc/persistence-schema-test")
  "files beneath persisted directories must fail";
assert require "epsilon" (rejects "/var/lib/nixos") "a directory cannot also be a file";
assert require "epsilon" (rejects "/var/lib/./systemd/random-seed") "file paths must be canonical";
assert require "epsilon" (rejects "/var//lib/test") "directory paths must be canonical";
assert require "epsilon" (rejects "/var/lib/systemd/random-seed")
  "a disabled seed cannot be added explicitly";
pkgs.runCommandLocal "check-host-persistence" { } "touch $out"
