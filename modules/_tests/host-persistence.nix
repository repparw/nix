{
  inputs,
  lib,
  pkgs,
}:
let
  require =
    host: condition: message:
    lib.assertMsg condition "${host}: ${message}";
  hosts = inputs.self.nixosConfigurations;
  mkHost =
    host:
    let
      config = hosts.${host}.config;
    in
    {
      inherit host config;
      mounts = lib.filter (mount: lib.hasPrefix "/persist/" mount.what) config.systemd.mounts;
    };
  piHost = mkHost "pi";
  epsilonHost = mkHost "epsilon";
  pi = piHost.config;
  epsilon = epsilonHost.config;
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
  extraFile = {
    file = "/var/lib/persistence-schema-test";
    method = "symlink";
  };
  withExtraFile =
    (hosts.pi.extendModules {
      modules = [
        {
          modules.persistence.persistRandomSeed = false;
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
  assertPersistenceWiring =
    {
      host,
      config,
      mounts,
    }:
    let
      persistence = config.environment.persistence."/persist";
    in
    assert require host (
      config.sops.age.keyFile == "/persist/etc/sops/age/keys.txt"
    ) "SOPS must read the native identity from /persist";
    assert require host (lib.any (
      mount: mount.where == "/etc" && mount.what == "/persist/etc"
    ) mounts) "/etc must mount from /persist/etc";
    assert require host (lib.any (
      mount: mount.where == "/sysroot/var/lib/nixos" && mount.what == "/sysroot/persist/var/lib/nixos"
    ) config.boot.initrd.systemd.mounts) "/var/lib/nixos must mount from /persist in the initrd";
    assert require host (lib.any (
      entry: entry.file == "/var/lib/systemd/random-seed" && entry.method == "symlink"
    ) persistence.files) "the random seed must persist as a symlink";
    assert require host (lib.all (dir: lib.any (mount: mount.where == dir) mounts) [
      "/var/lib/fleet-unit-state"
      "/var/lib/fleet-health-metrics"
      "/var/lib/backup-exports"
      "/var/lib/host-recovery"
      "/var/lib/private/alloy"
    ]) "aspect-declared persistence directories must produce mounts";
    true;
  mkPersistenceResult =
    {
      host,
      config,
      mounts,
    }:
    let
      failures = lib.filter (assertion: !assertion.assertion) config.assertions;
    in
    assert require host (failures == [ ]) (
      lib.concatMapStringsSep "\n" (assertion: assertion.message) failures
    );
    {
      persistentMounts = map (mount: mount.where) mounts;
      earlySopsKey = config.sops.age.keyFile;
    };
  piResult =
    assert assertPersistenceWiring piHost;
    assert require "pi" (
      !(lib.any (mount: mount.where == "/home/repparw") piHost.mounts)
    ) "/home/repparw must use its own filesystem";
    mkPersistenceResult piHost;
  epsilonResult =
    assert assertPersistenceWiring epsilonHost;
    # The initrd owns the /nix bind. GRUB must resolve the backing
    # filesystem, or its runtime mount detection emits /store/... paths.
    assert require "epsilon" (
      !(epsilon.fileSystems ? "/nix")
    ) "the initrd must own the /nix bind mount";
    assert require "epsilon" (lib.any (
      mount: mount.where == "/home/repparw"
    ) epsilonHost.mounts) "/home/repparw must have a persistence mount";
    mkPersistenceResult epsilonHost;
in
assert lib.all
  (
    host:
    let
      config = hosts.${host}.config;
    in
    require host (
      config.sops.age.sshKeyPaths == [ ]
      && !config.sops.age.generateKey
      && config.sops.secrets.repparwPasswordHash.neededForUsers
      && lib.all (job: lib.elem "/etc" config.services.restic.backups.${job}.paths) [
        "offsite"
        "claro"
      ]
    ) "the pre-provisioned age identity must support early users and recovery without SSH"
  )
  [
    "alpha"
    "pi"
    "epsilon"
  ];
assert require "alpha" (
  hosts.alpha.config.sops.age.keyFile == "/etc/sops/age/keys.txt"
) "SOPS must read the native identity from /etc";
assert require "alpha" (
  !(hosts.alpha.config.environment ? persistence)
  && !(hosts.alpha.config.modules.persistence.enable or false)
) "persistence must be absent";
assert require "pi" (lib.elem "/boot/firmware" pi.services.restic.backups.offsite.paths)
  "offsite backup must include /boot/firmware";
assert require "epsilon" (lib.elem "/boot/efi" epsilon.services.restic.backups.offsite.paths)
  "offsite backup must include /boot/efi";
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
  map (entry: { inherit (entry) file method; }) withExtraFile.environment.persistence."/persist".files
  == [ extraFile ]
  && lib.all (a: a.assertion) withExtraFile.assertions
) "unrelated files must persist when the random seed is disabled";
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
pkgs.writeText "host-persistence-evaluation.json" (
  builtins.toJSON {
    pi = piResult;
    epsilon = epsilonResult;
  }
)
