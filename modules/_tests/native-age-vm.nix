{ inputs, pkgs }:
let
  bootstrap = pkgs.writeShellApplication {
    name = "seed-age-fixture";
    runtimeInputs = with pkgs; [
      age
      coreutils
      gnugrep
      openssl
      restic
      sops
      ssh-to-age
    ];
    text = ''
      umask 077
      export HOME=/run/fixture
      mkdir -p "$HOME"
      cd "$HOME"
      export RESTIC_REPOSITORY=/vault/repo RESTIC_PASSWORD_FILE=/run/fixture/password
      if test -e /persist/credentials; then
        exit 0
      fi
      if test -e /vault/repo; then
        echo 'Recovering from independent native escrow'
        age -d -i /escrow/recovery.key -o password /vault/password.age
        restic restore --verify latest --target /persist
        exit 0
      fi

      mkdir /persist/credentials
      cd /persist/credentials
      ssh-to-age < "$HOME/legacy.pub" > "$HOME/legacy.recipient"
      ssh-to-age -private-key -i "$HOME/legacy" > "$HOME/legacy.age"
      age-keygen -o host.key 2>/dev/null
      age-keygen -o /escrow/recovery.key 2>/dev/null
      age-keygen -y host.key > host.pub
      age-keygen -y /escrow/recovery.key > recovery.pub
      grep -q '^age1pq' host.pub
      grep -q '^age1pq' recovery.pub
      hash=$(openssl rand -hex 24 | openssl passwd -6 -stdin)
      printf 'password: "%s"\nservice: "rollback"\n' "$hash" > "$HOME/input.yaml"
      sops encrypt --age "$(cat "$HOME/legacy.recipient")" "$HOME/input.yaml" > "$HOME/legacy.yaml"
      cp "$HOME/legacy.yaml" dual.yaml
      printf 'creation_rules:\n  - age: "%s,%s,%s"\n' "$(cat "$HOME/legacy.recipient")" "$(cat host.pub)" "$(cat recovery.pub)" > "$HOME/rules.yaml"
      SOPS_AGE_KEY_FILE="$HOME/legacy.age" sops --config "$HOME/rules.yaml" updatekeys -y dual.yaml > "$HOME/rewrap.log" 2>&1
      SOPS_AGE_KEY_FILE="$HOME/legacy.age" sops decrypt dual.yaml >/dev/null
      printf 'creation_rules:\n  - age: "%s,%s"\n' "$(cat host.pub)" "$(cat recovery.pub)" > "$HOME/rules.yaml"
      cp dual.yaml native.yaml
      export SOPS_AGE_KEY_FILE=$PWD/host.key
      sops --config "$HOME/rules.yaml" updatekeys -y native.yaml >> "$HOME/rewrap.log" 2>&1
      sops rotate --in-place native.yaml
      sops set native.yaml '["service"]' '"native"'
      next_hash=$(openssl rand -hex 24 | openssl passwd -6 -stdin)
      sops set native.yaml '["password"]' "\"$next_hash\""
      if SOPS_AGE_KEY_FILE="$HOME/legacy.age" sops decrypt native.yaml > /dev/null 2>&1; then
        exit 1
      fi
      openssl rand -hex 32 > "$RESTIC_PASSWORD_FILE"
      age -R recovery.pub -o /vault/password.age "$RESTIC_PASSWORD_FILE"
      restic init
    '';
  };
in
pkgs.testers.runNixOSTest {
  name = "native-age-boot-recovery";
  nodes.machine = { config, lib, ... }: {
    imports = [ inputs.sops-nix.nixosModules.sops ];
    networking.dhcpcd.enable = lib.mkForce false;
    virtualisation = {
      cores = 1;
      vlans = [ ];
      qemu.networkingOptions = lib.mkForce [ "-nic none" ];
      memorySize = 1024;
      diskImage = null;
      emptyDiskImages = [
        384
        384
        64
      ];
      fileSystems = {
        "/".neededForBoot = true;
        "/persist" = {
          device = "/dev/vda";
          fsType = "ext4";
          neededForBoot = true;
          noCheck = true;
        };
        "/escrow" = {
          device = "/dev/vdc";
          fsType = "ext4";
          neededForBoot = true;
          noCheck = true;
        };
        "/vault" = {
          device = "/dev/vdb";
          fsType = "ext4";
          neededForBoot = true;
          noCheck = true;
        };
      };
    };
    boot.initrd.systemd.services.prepare-disks = {
      requiredBy = [
        "sysroot-persist.mount"
        "sysroot-vault.mount"
        "sysroot-escrow.mount"
      ];
      before = [
        "sysroot-persist.mount"
        "sysroot-vault.mount"
        "sysroot-escrow.mount"
      ];
      after = [
        "dev-vda.device"
        "dev-vdb.device"
        "dev-vdc.device"
      ];
      requires = [
        "dev-vda.device"
        "dev-vdb.device"
        "dev-vdc.device"
      ];
      unitConfig.DefaultDependencies = false;
      serviceConfig.Type = "oneshot";
      script = ''
        for dev in /dev/vda /dev/vdb /dev/vdc; do
          if ! ${pkgs.util-linux}/bin/blkid "$dev"; then
            ${pkgs.e2fsprogs}/bin/mkfs.ext4 "$dev"
          fi
        done
      '';
    };
    boot.initrd.systemd.services.seed-legacy = {
      requiredBy = [ "initrd-nixos-activation.service" ];
      before = [ "initrd-nixos-activation.service" ];
      after = [
        "sysroot-persist.mount"
        "sysroot-vault.mount"
        "sysroot-escrow.mount"
        "sysroot-run.mount"
      ];
      requires = [
        "sysroot-persist.mount"
        "sysroot-vault.mount"
        "sysroot-escrow.mount"
        "sysroot-run.mount"
      ];
      unitConfig.DefaultDependencies = false;
      serviceConfig.Type = "oneshot";
      script = ''
        if ! test -e /sysroot/vault/repo && ! test -e /sysroot/persist/credentials; then
          ${pkgs.coreutils}/bin/mkdir -m 0700 -p /sysroot/run/fixture
          ${pkgs.openssh}/bin/ssh-keygen -q -t ed25519 -N "" -f /sysroot/run/fixture/legacy
        fi
      '';
    };
    boot.initrd.systemd.storePaths = [
      pkgs.util-linux
      pkgs.e2fsprogs
      pkgs.openssh
      pkgs.coreutils
    ];
    system.activationScripts.seedFixture = lib.stringAfter [ "specialfs" ] ''
      ${lib.getExe bootstrap}
    '';
    system.activationScripts.setupSecretsForUsers.deps = [ "seedFixture" ];
    sops = {
      validateSopsFiles = false;
      defaultSopsFile = "/persist/credentials/native.yaml";
      age = {
        keyFile = "/persist/credentials/host.key";
        sshKeyPaths = [ ];
        generateKey = false;
      };
      gnupg.sshKeyPaths = [ ];
      secrets.bootstrap = {
        key = "password";
        neededForUsers = true;
      };
      secrets.service = { };
    };
    users.mutableUsers = false;
    users.users.probe = {
      isNormalUser = true;
      hashedPasswordFile = config.sops.secrets.bootstrap.path;
    };
    specialisation.rollback.configuration.sops.defaultSopsFile =
      lib.mkForce "/persist/credentials/dual.yaml";
    environment.systemPackages = with pkgs; [
      age
      sops
      restic
    ];
    system.stateVersion = "26.05";
  };
  testScript = ''
    import os
    from datetime import timedelta

    def verify(marker: str) -> None:
        machine.succeed("test $(stat -c %a:%u /persist/credentials/host.key) = 600:0")
        machine.succeed("test -s /run/secrets-for-users/bootstrap && getent shadow probe | cut -d: -f2 | tr -d '\\n' | cmp -s - /run/secrets-for-users/bootstrap")
        machine.succeed(f"grep -qx {marker} /run/secrets/service")
        machine.succeed("age-keygen -y /persist/credentials/host.key | cmp -s - /persist/credentials/host.pub")

    with subtest("Provision synthetic identities and decrypt before user creation"):
        machine.start(allow_reboot=True)
        machine.wait_for_unit("multi-user.target", timeout=timedelta(seconds=90))
        verify("native")
        machine.succeed("test -s /run/fixture/legacy.age; test $(findmnt -no FSTYPE /) = tmpfs")
        machine.succeed("cd /persist; RESTIC_PASSWORD_FILE=/run/fixture/password restic -r /vault/repo backup credentials")
        machine.succeed("sha256sum /persist/credentials/host.pub > /vault/expected; sync")

    with subtest("Cold boot without the legacy identity"):
        machine.reboot()
        machine.wait_for_unit("multi-user.target", timeout=timedelta(seconds=90))
        machine.succeed("test ! -e /run/fixture/legacy && test ! -e /run/fixture/legacy.age")
        verify("native")
        machine.succeed("sha256sum -c /vault/expected")

    with subtest("Recover a blank persistence disk using only escrow and the encrypted snapshot"):
        machine.shutdown()
        disk = machine.state_dir / "empty0.qcow2"
        os.rename(disk, machine.state_dir / "lost.qcow2")
        machine.start()
        machine.wait_for_unit("multi-user.target", timeout=timedelta(seconds=90))
        machine.succeed("test ! -e /run/fixture/legacy.age && sha256sum -c /vault/expected")
        machine.succeed("SOPS_AGE_KEY_FILE=/escrow/recovery.key sops decrypt /persist/credentials/native.yaml >/dev/null")
        verify("native")

    with subtest("Roll back to dual recipients and return to native without SSH keys"):
        machine.succeed("install -m 0600 /run/secrets-for-users/bootstrap /run/native-hash")
        original = machine.succeed("readlink -f /run/current-system").strip()
        machine.succeed(f"{original}/specialisation/rollback/bin/switch-to-configuration test")
        verify("rollback")
        machine.fail("cmp -s /run/native-hash /run/secrets-for-users/bootstrap")
        machine.succeed(f"{original}/bin/switch-to-configuration test")
        machine.succeed("cmp -s /run/native-hash /run/secrets-for-users/bootstrap")
        verify("native")
  '';
}
