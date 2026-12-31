{
  hosts,
  lib,
  pkgs,
}:
let
  checkHost =
    name:
    let
      host = hosts.${name}.config;
      root = host.fileSystems."/";
      persistence = host.environment.persistence."/persist";
    in
    lib.assertMsg (
      root.fsType == "tmpfs"
      && root.device == "tmpfs"
      &&
        lib.unique root.options == [
          "x-initrd.mount"
          "mode=0755"
          "size=50%"
        ]
      && host.fileSystems."/persist".neededForBoot
      && persistence.enable
      && lib.any (entry: entry.directory == "/etc") persistence.directories
      && host.boot.initrd.systemd.services ? check-persistence-state
    ) "${name} must boot on tmpfs with persistent /etc and the initrd readiness check";
  alpha = hosts.alpha.config;
  alphaDirs = map (entry: entry.directory) alpha.environment.persistence."/persist".directories;
  withConfig = host: module: (host.extendModules { modules = [ module ]; }).config;
  sameFs = withConfig hosts.pi {
    fileSystems."/".device = lib.mkForce hosts.pi.config.fileSystems."/persist".device;
  };
  extraDir = "/var/lib/persistence-schema-dir";
  extraFile = "/var/lib/persistence-schema-test";
  withExtra = withConfig hosts.pi {
    modules.persistence.persistRandomSeed = false;
    modules.persistence.directories = [ extraDir ];
    modules.persistence.files = [ extraFile ];
  };
  invalidFiles = [
    "/etc/ssh/persistence-schema-test"
    "/var/lib/nixos"
    "/var/lib/./systemd/random-seed"
    "/var/lib/systemd/random-seed"
  ];
  invalidPersistence = withConfig hosts.epsilon {
    fileSystems."/persist".neededForBoot = lib.mkForce false;
    modules.persistence.mutableAccounts = lib.mkForce false;
    modules.persistence.directories = [
      "/var/lib/fleet-unit-state"
      "/var//lib/test"
    ];
    modules.persistence.files = invalidFiles;
    modules.persistence.persistRandomSeed = false;
  };
  errors = map (a: a.message) (lib.filter (a: !a.assertion) invalidPersistence.assertions);
  rejects =
    expected:
    lib.assertMsg (lib.any (lib.hasInfix expected) errors) "Missing persistence error for ${expected}";
in
assert lib.all checkHost (lib.attrNames hosts);
assert lib.all rejects (
  invalidFiles
  ++ [
    "Host persistence requires"
    "Mutable passwords require"
    "Duplicate persisted directories declared:"
    "/var//lib/test"
  ]
);
assert lib.assertMsg (
  sameFs.environment.persistence."/persist".files == [ ]
) "pi must omit the seed when root and persistence share a filesystem";
assert lib.assertMsg (
  map (entry: entry.file) withExtra.environment.persistence."/persist".files == [ extraFile ]
  && lib.any (
    mount: mount.where == extraDir && mount.what == "/persist${extraDir}"
  ) withExtra.systemd.mounts
  && lib.all (a: a.assertion) withExtra.assertions
) "aspect-declared files and directories must persist when the random seed is disabled";
assert lib.assertMsg (
  alpha.fileSystems."/persist".device == alpha.fileSystems."/nix".device
  && lib.elem "subvol=@" alpha.fileSystems."/persist".options
  && lib.all (dir: lib.elem dir alphaDirs) [
    "/var/lib"
    "/var/log"
    "/git"
  ]
  && lib.all (job: lib.elem "/git" alpha.services.restic.backups.${job}.paths) [
    "offsite"
    "claro"
  ]
  && (builtins.head alpha.swapDevices).device == "/.swap/swapfile"
  && lib.elem "/persist" alpha.services.btrfs.autoScrub.fileSystems
  && !(lib.elem "/" alpha.services.btrfs.autoScrub.fileSystems)
  && lib.all (a: a.assertion) alpha.assertions
) "alpha must boot on tmpfs with its existing @ subvolume at /persist and back up /git";
pkgs.runCommandLocal "check-host-persistence" { } "touch $out"
