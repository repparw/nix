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
      den.aspects.nixvim
      den.aspects.repparw._.interactive
      den.aspects.streaming
    ];
  };

  den.aspects.server = {
    includes = [
      den.aspects.passwordless-sudo
    ];

    nixos.zramSwap.enable = true;

    # Always select the CLI on headless hosts. Until nixpkgs#555814 is pinned,
    # the temporary upstream overlay provides t3code-server instead.
    provides.to-users.homeManager =
      { pkgs, ... }:
      {
        home.backup.requiredDirectories = [
          "services"
          ".ssh"
        ];
        home.backup.paths = [
          "Documents"
          "Pictures"
        ];
        programs.t3code.package = if pkgs ? t3code-cli then pkgs.t3code-cli else pkgs.t3code-server;
      };
  };
}
