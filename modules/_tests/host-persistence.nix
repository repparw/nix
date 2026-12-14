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
  withExtraFile =
    (hosts.epsilon.extendModules {
      modules = [
        {
          modules.persistence.files = [
            {
              file = "/etc/persistence-schema-test";
              method = "symlink";
            }
          ];
        }
      ];
    }).config;
  withDuplicateDir =
    (hosts.epsilon.extendModules {
      modules = [
        {
          modules.persistence.directories = [ "/var/lib/fleet-unit-state" ];
        }
      ];
    }).config;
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
      config.sops.age.sshKeyPaths == [ "/persist/etc/ssh/ssh_host_ed25519_key" ]
    ) "SOPS must read the SSH host key from /persist";
    assert require host (lib.any (
      mount: mount.where == "/etc" && mount.what == "/persist/etc"
    ) mounts) "/etc must mount from /persist/etc";
    assert require host (lib.any (
      mount: mount.where == "/sysroot/var/lib/nixos" && mount.what == "/sysroot/persist/var/lib/nixos"
    ) config.boot.initrd.systemd.mounts) "/var/lib/nixos must mount from /persist in the initrd";
    assert require host (lib.any (
      entry: entry.file == "/var/lib/systemd/random-seed" && entry.method == "symlink"
    ) persistence.files) "the random seed must persist as a symlink";
    assert require host (
      lib.all (
        dir: lib.any (mount: mount.where == dir) mounts
      ) [
        "/var/lib/fleet-unit-state"
        "/var/lib/fleet-health-metrics"
        "/var/lib/backup-exports"
        "/var/lib/host-recovery"
        "/var/lib/private/alloy"
      ]
    ) "aspect-declared persistence directories must produce mounts";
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
      earlySopsKey = builtins.head config.sops.age.sshKeyPaths;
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
assert require "epsilon with modules.persistence.files entry" (lib.any (
  entry: entry.file == "/etc/persistence-schema-test" && entry.method == "symlink"
) withExtraFile.environment.persistence."/persist".files) "modules.persistence.files must feed environment.persistence";
assert require "epsilon with duplicate persisted directory" (lib.any (
  assertion: !assertion.assertion && lib.hasPrefix "Duplicate persisted directories declared:" assertion.message
) withDuplicateDir.assertions) "duplicate persisted directories must fail assertions";
pkgs.writeText "host-persistence-evaluation.json" (
  builtins.toJSON {
    pi = piResult;
    epsilon = epsilonResult;
  }
)
