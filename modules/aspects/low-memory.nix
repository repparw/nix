_: {
  den.aspects.low-memory.nixos = {
    boot.tmp.useTmpfs = false;

    swapDevices = [
      {
        device = "/var/lib/swapfile";
        size = 4096;
      }
    ];

    nix.settings = {
      min-free = 1024 * 1024 * 1024;
      max-free = 3 * 1024 * 1024 * 1024;
    };
  };
}
