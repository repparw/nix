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
  alphaHost = mkHost "alpha";
  pi = piHost.config;
  epsilon = epsilonHost.config;
  alpha = alphaHost.config;
  alphaUnprepared =
    (hosts.alpha.extendModules {
      modules = [
        {
          modules.persistence.enable = true;
          modules.persistence.mutableAccounts = true;
        }
      ];
    }).config;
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
  !alpha.modules.persistence.enable
) "persistence must be disabled by default";
assert require "alpha" (
  !alpha.environment.persistence."/persist".enable
) "/persist persistence must be disabled by default";
assert require "alpha" (
  alpha.fileSystems."/".fsType == "btrfs"
) "root filesystem must remain btrfs";
assert require "alpha" (
  !(alpha.fileSystems ? "/persist")
) "/persist filesystem must not be declared";
assert require "alpha" (alphaHost.mounts == [ ]) "no persistence mounts may be active";
assert require "alpha" (
  !(alpha.boot.initrd.systemd.services ? check-persistence-state)
) "initrd persistence guard must be absent";
assert require "alpha" (
  (builtins.head alpha.swapDevices).device == "/.swap/swapfile"
) "swap device must remain /.swap/swapfile while disabled";
assert require "alpha" (lib.all
  (
    path:
    lib.any (
      entry: (if builtins.isString entry then entry else entry.directory) == path
    ) alpha.environment.persistence."/persist".directories
  )
  [
    "/home"
    "/var/log"
    "/var/lib/nixos"
    "/var/lib/nixos-containers"
    "/var/lib"
  ]
) "disabled persistence inventory must include required alpha directories";
assert require "alpha with unprepared persistence" (
  (builtins.head alphaUnprepared.swapDevices).device == "/persist/swapfile"
) "enabling persistence must select /persist/swapfile";
assert require "alpha with unprepared persistence" (lib.any (
  assertion: !assertion.assertion && lib.hasPrefix "Alpha persistence requires" assertion.message
) alphaUnprepared.assertions) "expected an assertion about Alpha tmpfs-root layout";
assert require "alpha with unprepared persistence" (lib.any (
  assertion: !assertion.assertion && lib.hasPrefix "Host persistence requires" assertion.message
) alphaUnprepared.assertions) "expected an assertion about persistence boot readiness";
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
pkgs.writeText "host-persistence-evaluation.json" (
  builtins.toJSON {
    pi = piResult;
    epsilon = epsilonResult;
    alpha = {
      disabledByDefault = true;
      rootFilesystem = alpha.fileSystems."/".fsType;
      swapFile = (builtins.head alpha.swapDevices).device;
      persistentMounts = [ ];
    };
  }
)
