{
  inputs,
  pkgs,
}:
let
  persistence = (import ../aspects/persistence.nix { inherit inputs; }).den.aspects.persistence.nixos;
  fixture =
    pkgs.runCommand "persistence-test-credentials"
      {
        nativeBuildInputs = [
          pkgs.openssh
          pkgs.age
          pkgs.sops
          pkgs.openssl
        ];
      }
      ''
        mkdir -p "$out"
        ssh-keygen -q -t mldsa44-ed25519 -N "" -f "$out/ssh_host_mldsa44_ed25519_key"
        age-keygen -pq -o "$out/keys.txt" 2>/dev/null
        recipient=$(age-keygen -y "$out/keys.txt")
        [[ "$recipient" == age1pq1* ]]
        hash=$(printf '%s' 'Bootstrap-Test-Only-4321!' | openssl passwd -6 -stdin)
        printf 'password: "%s"\n' "$hash" > secret.yaml
        sops --encrypt --age "$recipient" --input-type yaml --output-type yaml secret.yaml > "$out/secret.yaml"
      '';
  machine = { config, ... }: {
    imports = [
      persistence
      inputs.sops-nix.nixosModules.sops
    ];
    modules.persistence = {
      enable = true;
      mutableAccounts = true;
      files = [
        {
          file = "/var/lib/persistence-schema-test";
          method = "symlink";
        }
      ];
    };
    virtualisation.diskImage = null;
    virtualisation.memorySize = 1024;
    virtualisation.fileSystems."/".neededForBoot = true;
    virtualisation.fileSystems."/persist" = {
      device = "/dev/disk/by-label/persist";
      fsType = "ext4";
      neededForBoot = true;
      noCheck = true;
      options = [ "x-systemd.device-timeout=10s" ];
    };
    modules.persistence.directories = [
      {
        directory = "/home/repparw";
        user = "repparw";
        group = "users";
        mode = "0700";
      }
      "/var/lib/auto-update"
    ];
    sops.age.sshKeyPaths = [ ];
    sops.secrets.bootstrap = {
      sopsFile = "${fixture}/secret.yaml";
      key = "password";
      neededForUsers = true;
    };
    users.mutableUsers = true;
    users.users.repparw = {
      isNormalUser = true;
      hashedPasswordFile = config.sops.secrets.bootstrap.path;
    };
    services.openssh.enable = true;
    networking.hostName = "alpha";
    networking.useDHCP = false;
    environment.systemPackages = [
      pkgs.sops
      pkgs.age
      pkgs.restic
      pkgs.acl
      pkgs.attr
    ];
    system.stateVersion = "26.05";
    virtualisation.emptyDiskImages = [ 512 ];
    boot.initrd.systemd.storePaths = [
      pkgs.e2fsprogs
      pkgs.util-linux
      pkgs.coreutils
      fixture
    ];
    boot.initrd.systemd.services.prepare-test-disk = {
      wantedBy = [ "initrd.target" ];
      requiredBy = [ "sysroot-persist.mount" ];
      before = [ "sysroot-persist.mount" ];
      after = [ "dev-vda.device" ];
      requires = [ "dev-vda.device" ];
      unitConfig.DefaultDependencies = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        if ! ${pkgs.util-linux}/bin/blkid /dev/vda; then
          ${pkgs.e2fsprogs}/bin/mkfs.ext4 -L persist /dev/vda
          ${pkgs.coreutils}/bin/mkdir -p /seed
          ${pkgs.util-linux}/bin/mount /dev/vda /seed
          ${pkgs.coreutils}/bin/mkdir -p /seed/etc/ssh /seed/var/lib/nixos
          ${pkgs.coreutils}/bin/cp ${fixture}/ssh_host_mldsa44_ed25519_key* /seed/etc/ssh/
          ${pkgs.coreutils}/bin/chmod 0600 /seed/etc/ssh/ssh_host_mldsa44_ed25519_key
          ${pkgs.coreutils}/bin/install -d -m 0700 /seed/etc/sops/age
          ${pkgs.coreutils}/bin/install -m 0600 ${fixture}/keys.txt /seed/etc/sops/age/keys.txt
          echo '0123456789abcdef0123456789abcdef' > /seed/etc/machine-id
          echo 'root:!:1::::::' > /seed/etc/shadow
          echo '${config.networking.hostName}' > /seed/.host-persistence-ready
          ${pkgs.util-linux}/bin/umount /seed
        fi
      '';
    };
  };
  setup = ''
    machine.start(allow_reboot=True)
    machine.wait_for_unit("multi-user.target")
    machine.succeed("test $(findmnt -n -o FSTYPE /) = tmpfs")
    machine.succeed("test $(findmnt -n -o FSTYPE /etc) = ext4")
    machine.succeed("test -s /run/secrets-for-users/bootstrap")
    machine.succeed("install -m 0600 /etc/machine-id /persist/expected-machine-id")
    machine.succeed("cp /etc/ssh/ssh_host_mldsa44_ed25519_key /persist/expected-ssh-key")
    machine.succeed("id -u repparw > /persist/expected-uid")
    machine.succeed("touch /var/lib/auto-update/PAUSE; echo state > /home/repparw/state")
    machine.succeed("setfattr -n user.recovery -v preserved /home/repparw/state; setfacl -m u:nobody:r /home/repparw/state")
    machine.succeed("touch /var/lib/systemd/timers/stamp-test.timer; echo ephemeral > /should-disappear")
    machine.succeed("echo standalone > /var/lib/persistence-schema-test")

    machine.succeed("printf 'Changed-Test-Only-9876!\\nChanged-Test-Only-9876!\\n' | passwd repparw")
    machine.succeed("getent shadow repparw | cut -d: -f2 > /persist/expected-password")
    machine.succeed("/run/current-system/activate")
    machine.succeed("getent shadow repparw | cut -d: -f2 > /run/actual-password; cmp -s /persist/expected-password /run/actual-password")
  '';

  boot = ''
    with subtest("A real passwd update survives activation and reboot"):
        machine.reboot()
        machine.wait_for_unit("multi-user.target")
        machine.succeed("getent shadow repparw | cut -d: -f2 > /run/actual-password; cmp -s /persist/expected-password /run/actual-password")
        machine.fail("test -e /should-disappear")
        machine.succeed("grep -qx standalone /var/lib/persistence-schema-test")
        machine.succeed("test /var/lib/persistence-schema-test -ef /persist/var/lib/persistence-schema-test")
        machine.succeed("cmp -s /persist/expected-machine-id /etc/machine-id; cmp -s /persist/expected-ssh-key /etc/ssh/ssh_host_mldsa44_ed25519_key")
        machine.succeed("id -u repparw > /run/actual-uid; cmp -s /persist/expected-uid /run/actual-uid")
        machine.succeed("test -e /var/lib/auto-update/PAUSE; test -e /var/lib/systemd/timers/stamp-test.timer")
        machine.succeed("grep -qx state /home/repparw/state")

    with subtest("Recover identity and home data after losing the temporary root"):
        # The home bind shares a device with /persist. Nested tmpfs data needs an explicit path.
        machine.succeed("mkdir /home/repparw/bind /home/repparw/volatile /home/repparw/explicit")
        machine.succeed("mount --bind /persist/var/lib/auto-update /home/repparw/bind")
        machine.succeed("mount -t tmpfs tmpfs /home/repparw/volatile")
        machine.succeed("mount -t tmpfs tmpfs /home/repparw/explicit")
        machine.succeed("touch /home/repparw/volatile/skip; echo keep > /home/repparw/explicit/keep")
        restic = "RESTIC_PASSWORD=fixture restic -r /persist/test-repository "
        machine.succeed(restic + "init")
        machine.succeed(restic + "backup --one-file-system /etc /home/repparw /home/repparw/explicit")
        machine.succeed("echo ephemeral > /after-backup-ephemeral; sync")
        machine.crash()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.fail("test -e /after-backup-ephemeral")
        machine.succeed("test -e /var/lib/auto-update/PAUSE; test -s /run/secrets-for-users/bootstrap")
        machine.succeed("getent shadow repparw | cut -d: -f2 > /run/actual-password; cmp -s /persist/expected-password /run/actual-password")
        machine.succeed(restic + "restore --verify latest --target /restored")
        machine.succeed("cmp /etc/shadow /restored/etc/shadow")
        machine.succeed("cmp /persist/expected-ssh-key /restored/etc/ssh/ssh_host_mldsa44_ed25519_key")
        machine.succeed("test $(stat -c %a /restored/etc/shadow) = $(stat -c %a /etc/shadow)")
        machine.succeed("test -e /restored/home/repparw/bind/PAUSE")
        machine.fail("test -e /restored/home/repparw/volatile/skip")
        machine.succeed("grep -qx keep /restored/home/repparw/explicit/keep")
        machine.succeed("test $(stat -c %u:%g /restored/home/repparw/state) = $(stat -c %u:%g /home/repparw/state)")
        machine.succeed("getfattr --only-values -n user.recovery /restored/home/repparw/state | grep -qx preserved")
        machine.succeed("getfacl -cp /home/repparw/state > /run/acl-before; getfacl -cp /restored/home/repparw/state > /run/acl-after; cmp -s /run/acl-before /run/acl-after")
        machine.succeed("cmp -s /persist/etc/sops/age/keys.txt /restored/etc/sops/age/keys.txt")
        machine.succeed("SOPS_AGE_KEY_FILE=/restored/etc/sops/age/keys.txt sops --decrypt ${fixture}/secret.yaml > /dev/null")

    with subtest("Without the persist volume normal boot fails"):
        machine.succeed("${pkgs.e2fsprogs}/bin/e2label /dev/vda offline")
        machine.shutdown()
        machine.start()
        machine.wait_for_console_text("Timed out waiting for device", timeout=90)
        machine.wait_for_console_text("Dependency failed", timeout=30)
        machine.crash()
  '';

  recovery = ''
    import os
    import subprocess

    def check_offline_recovery(path: str, message: str) -> None:
        machine.succeed(f"mv /persist{path} /persist{path}.saved; sync")
        machine.shutdown()
        machine.start()
        machine.wait_for_console_text(message, timeout=90)
        machine.crash()
        disk = machine.state_dir / "empty0.qcow2"
        raw = machine.state_dir / "rescue.raw"
        repaired = machine.state_dir / "repaired.qcow2"
        subprocess.run(["${pkgs.qemu}/bin/qemu-img", "convert", "-f", "qcow2", "-O", "raw", str(disk), str(raw)], check=True)
        checked = subprocess.run(["${pkgs.e2fsprogs}/bin/e2fsck", "-fy", str(raw)])
        assert checked.returncode in (0, 1)
        subprocess.run(["${pkgs.e2fsprogs}/bin/debugfs", "-w", "-R", f"ln {path}.saved {path}", str(raw)], check=True)
        subprocess.run(["${pkgs.e2fsprogs}/bin/debugfs", "-w", "-R", f"unlink {path}.saved", str(raw)], check=True)
        subprocess.run(["${pkgs.qemu}/bin/qemu-img", "convert", "-f", "raw", "-O", "qcow2", str(raw), str(repaired)], check=True)
        os.replace(repaired, disk)
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.succeed("getent shadow repparw | cut -d: -f2 > /run/actual-password; cmp -s /persist/expected-password /run/actual-password")
        machine.succeed("test -s /run/secrets-for-users/bootstrap; test -e /var/lib/auto-update/PAUSE")

    with subtest("A missing age identity stops activation even when the SSH host key is present"):
        check_offline_recovery("/etc/sops/age/keys.txt", "Missing or unsafe persistent SOPS identity")

    with subtest("An unprepared volume fails before activation and can be rescued offline"):
        check_offline_recovery("/.host-persistence-ready", "Persistence state is not prepared for this host")
  '';

  run =
    name: script:
    pkgs.testers.runNixOSTest {
      name = "host-persistence-${name}";
      nodes = { inherit machine; };
      testScript = setup + script;
    };
in
pkgs.linkFarm "host-persistence-vm" {
  boot = run "boot" boot;
  recovery = run "recovery" recovery;
}
