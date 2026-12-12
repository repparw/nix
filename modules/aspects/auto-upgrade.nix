{
  den,
  inputs,
  lib,
  ...
}:
{
  den.aspects.auto-upgrade.nixos = {
    system.configurationRevision = inputs.self.rev or (inputs.self.dirtyRev or null);

    system.autoUpgrade = {
      enable = true;
      flake = "github:repparw/nix/deploy";
      upgrade = false;
      operation = "switch";
      dates = "03:30";
      randomizedDelaySec = "10min";
      persistent = true;
      allowReboot = lib.mkDefault false;
    };
  };

  # Headless servers reboot into new kernels/initrds during their maintenance window.
  den.aspects.server.nixos.system.autoUpgrade = {
    allowReboot = true;
    rebootWindow = {
      lower = "03:00";
      upper = "05:00";
    };
  };
}
