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
  alpha = hosts.alpha.config;
  alphaEnabled =
    (hosts.alpha.extendModules {
      modules = [
        (import ../aspects/persistence.nix { inherit inputs; }).den.aspects.persistence.nixos
        { modules.persistence.files = [ "/var/alpha-test" ]; }
      ];
    }).config;
  pi = hosts.pi.config;
  sameFs =
    (hosts.pi.extendModules {
      modules = [
        { fileSystems."/".device = lib.mkForce pi.fileSystems."/persist".device; }
      ];
    }).config;
  extraDir = "/var/lib/persistence-schema-dir";
  extraFile = "/var/lib/persistence-schema-test";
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
  map (entry: entry.file) withExtra.environment.persistence."/persist".files == [ extraFile ]
  && lib.any (
    mount: mount.where == extraDir && mount.what == "/persist${extraDir}"
  ) withExtra.systemd.mounts
  && lib.all (a: a.assertion) withExtra.assertions
) "aspect-declared files and directories must persist when the random seed is disabled";
assert require "alpha persistence disabled by default" (
  alpha.fileSystems."/".fsType == "btrfs"
  && lib.elem "subvol=@persist" alpha.fileSystems."/persist".options
  && !(alpha.environment ? persistence)
  && lib.elem "/var/lib" (map (entry: entry.directory) alpha.modules.persistence.directories)
  && !(alpha.boot.initrd.systemd.services ? check-persistence-state)
  && (builtins.head alpha.swapDevices).device == "/.swap/swapfile"
  && lib.elem "/" alpha.services.btrfs.autoScrub.fileSystems
) "alpha must keep its persistent Btrfs root until the gated trial";
assert require "alpha persistence enabled layout"
  (
    alphaEnabled.fileSystems."/".fsType == "tmpfs"
    && alphaEnabled.fileSystems."/".device == "tmpfs"
    &&
      alphaEnabled.fileSystems."/".options == [
        "x-initrd.mount"
        "mode=0755"
        "size=50%"
      ]
    && alphaEnabled.fileSystems."/persist".device == alpha.fileSystems."/".device
    && alphaEnabled.fileSystems."/persist".options == alpha.fileSystems."/".options
    && alphaEnabled.fileSystems."/persist".neededForBoot
    && alphaEnabled.environment.persistence."/persist".enable
    &&
      map (entry: entry.file) alphaEnabled.environment.persistence."/persist".files
      == [ "/var/alpha-test" ]
    && alphaEnabled.boot.initrd.systemd.services ? check-persistence-state
    && (builtins.head alphaEnabled.swapDevices).device == "/.swap/swapfile"
    && lib.elem "/persist" alphaEnabled.services.btrfs.autoScrub.fileSystems
    && !(lib.elem "/" alphaEnabled.services.btrfs.autoScrub.fileSystems)
    && lib.all (a: a.assertion) alphaEnabled.assertions
  )
  "enabling alpha persistence must select the tmpfs root over the existing @ backing with all assertions passing";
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
pkgs.runCommandLocal "check-host-persistence" { } "touch $out"
