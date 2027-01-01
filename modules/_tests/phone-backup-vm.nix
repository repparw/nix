{ pkgs, phone }:
let
  keys = import (pkgs.path + "/nixos/tests/ssh-keys.nix") pkgs;
in
pkgs.testers.runNixOSTest {
  name = "phone-backup";
  nodes.machine = { config, lib, ... }: {
    imports = [
      phone
      (import ../aspects/backup.nix { den = null; }).den.aspects.backup.nixos
      (import ../aspects/persistence.nix { inputs = { }; }).den.aspects.persistence.provides.schema.nixos
    ];
    # Keep both test revisions despite running them within the same minute.
    modules.backup.verifiedDrive = true;
    modules.backup.retentionArgs = [ "--keep-last 2" ];
    modules.phoneBackup.publicKeyFile = builtins.toFile "phone.pub" keys.snakeOilEd25519PublicKey;
    virtualisation.memorySize = 2304;
    virtualisation.diskSize = 4096;
    networking.useDHCP = false;
    environment.etc."phone-test-vm".text = "disposable";
    services.openssh = {
      enable = true;
      settings.PasswordAuthentication = false;
      hostKeys = [
        {
          path = "/etc/ssh/ssh_host_ecdsa_key";
          type = "ecdsa";
          bits = 384;
        }
      ];
    };
    services.restic.backups = lib.genAttrs [ "offsite" "claro" ] (name: {
      repository = "/var/lib/test-repo-${name}";
      passwordFile = "/run/restic-password";
      initialize = true;
      timerConfig = null;
      paths = config.modules.backup.paths ++ [ "/var/lib/unrelated-fixture" ];
      exclude = config.modules.backup.excludes;
      extraBackupArgs = [ "--one-file-system" ];
    });
    environment.systemPackages = with pkgs; [
      rclone
      restic
      openssh
      e2fsprogs
      jq
    ];
    system.stateVersion = "26.05";
  };
  testScript = ''
    from datetime import timedelta

    machine.start()
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("sshd")
    machine.fail("journalctl -b | grep 'Found ordering cycle'")
    machine.succeed("systemctl is-system-running --wait")
    machine.fail("phone-backup-provision")
    machine.succeed("mkdir -p /home/repparw; truncate -s 1500M /home.ext4; mkfs.ext4 -q /home.ext4; mount -o loop /home.ext4 /home/repparw")
    machine.succeed("phone-backup-provision")
    machine.fail("phone-backup-provision")
    machine.succeed("systemctl start srv-phone.mount && systemctl start phone-storage-ready")
    machine.succeed("bash ${./phone-backup.sh} ${../scripts/backup/phone-profile.sh} ${keys.snakeOilEd25519PrivateKey}", timeout=timedelta(seconds=180))
  '';
}
