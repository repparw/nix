{ den, ... }:
{
  den.aspects.workstation = {
    provides.to-users.homeManager.home.backup.requiredDirectories = [
      "Documents"
      "Pictures"
    ];
    includes = [
      den.aspects.desktop
      den.aspects.gaming
      den.aspects.networking._.wireless
      den.aspects.nix-index
      den.aspects.neovim
      den.aspects.repparw._.interactive
      den.aspects.streaming
    ];
  };

  den.aspects.server = {
    includes = [
      den.aspects.passwordless-sudo
    ];

    nixos = {
      zramSwap.enable = true;
      nix.daemonIOSchedClass = "idle";
      systemd.services.nix-daemon.serviceConfig.Nice = 10;
      systemd.services.nixos-upgrade.serviceConfig = {
        Nice = 10;
        IOSchedulingClass = "idle";
      };
    };

    # Always select the CLI on headless hosts.
    provides.to-users.homeManager =
      { pkgs, ... }:
      {
        home.backup.requiredDirectories = [
          ".ssh"
        ];
        home.backup.paths = [
          "Documents"
          "Pictures"
        ];
        programs.t3code.package = pkgs.t3code-cli;
      };
  };
}
