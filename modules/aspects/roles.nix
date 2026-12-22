{ den, ... }:
{
  den.aspects.workstation = {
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

    nixos.zramSwap.enable = true;

    # Always select the CLI on headless hosts.
    provides.to-users.homeManager =
      { pkgs, ... }:
      {
        programs.t3code.package = pkgs.t3code-cli;
      };
  };
}
