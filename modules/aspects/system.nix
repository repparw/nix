{ lib, ... }:
let
  gtkAskpass = pkgs: "${pkgs.openssh-askpass}/libexec/gtk-ssh-askpass";
in
{
  den.aspects.system = {
    nixos =
      {
        config,
        pkgs,
        ...
      }:
      {
        i18n.defaultLocale = "en_IE.UTF-8";
        i18n.extraLocaleSettings.LC_MONETARY = "es_AR.UTF-8";

        time.timeZone = "America/Argentina/Buenos_Aires";
        # Chromium apps (e.g. Helium webapps) show UTC times unless
        # TZ is explicitly exported, even with correct /etc/localtime.
        environment.variables.TZ = config.time.timeZone;

        security = {
          rtkit.enable = true;
          polkit.enable = true;
          sudo.extraConfig = ''
            Defaults env_keep += "SUDO_ASKPASS"
            Defaults timestamp_timeout=60
            Defaults timestamp_type=global
          '';
        };

        services.earlyoom.enable = true;

        environment.systemPackages = [
          pkgs.neovim
          pkgs.openssh-askpass
        ];
        environment.variables = {
          SUDO_ASKPASS = lib.mkDefault (gtkAskpass pkgs);
          NIXOS_OZONE_WL = "1";
        };

      };
  };

  den.aspects.desktop.nixos = { pkgs, ... }: {
    environment.variables.SUDO_ASKPASS = pkgs.writeShellScript "desktop-sudo-askpass" ''
      # T3 can start before the compositor exports its display to the user manager.
      # Only the prompt needs the current session. Keep stdout connected to sudo.
      if [[ -n ''${T3CODE_THREAD_ID:-} && -z ''${SSH_CONNECTION:-} &&
            -z ''${WAYLAND_DISPLAY:-} && -z ''${DISPLAY:-} ]]; then
        exec ${pkgs.systemd}/bin/systemd-run --user --quiet --pipe --wait --collect --expand-environment=no -- ${gtkAskpass pkgs} "$@"
      fi
      exec ${gtkAskpass pkgs} "$@"
    '';
  };
}
