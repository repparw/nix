{
  den,
  ...
}:
{
  den.aspects.desktop = {
    includes = [ den.aspects.gui ];

    nixos =
      { lib, pkgs, ... }:
      {
        services.displayManager.autoLogin.enable = true;
        environment.systemPackages = [ pkgs.openssh-askpass ];
        environment.variables = {
          SUDO_ASKPASS = "${pkgs.openssh-askpass}/libexec/gtk-ssh-askpass";
          NIXOS_OZONE_WL = "1";
        };
        security.sudo.extraConfig = lib.mkBefore ''Defaults env_keep += "SUDO_ASKPASS"'';
      };

    provides.to-users = {
      includes = [
        den.aspects.gui
        den.aspects.activity-tracking
        den.aspects.file-manager
        den.aspects.obsidian
        den.aspects.spotifast
        den.aspects.ai._.gui
        den.aspects.ai._.t3code-connect-desktop
        den.aspects.ai._.browse-desktop
      ];

      user.extraGroups = [
        "render"
        "video"
      ];
    };
  };
}
