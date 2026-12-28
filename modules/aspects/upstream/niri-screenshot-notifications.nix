{ lib, ... }:
{
  # Niri 26.04 predates niri-wm/niri@73f503ec4b4f3964f8d40cb27f95f3860a3784a4.
  # It rejects send-notification and only sends screenshot notifications over D-Bus.
  den.aspects.gui.provides.niri.homeManager =
    { config, ... }:
    lib.mkIf (lib.versions.majorMinor config.wayland.windowManager.niri.package.version == "26.04") {
      programs.ashell.settings.notifications.blocklist = [ "^niri$" ];
      wayland.windowManager.niri.settings.binds = {
        Print.screenshot-screen._props = lib.mkForce { };
        "Mod+Print".screenshot-window._props = lib.mkForce { };
        "Mod+Shift+Print".screenshot._props = lib.mkForce { show-pointer = false; };
        "Ctrl+Shift+Print".screenshot._props = lib.mkForce { show-pointer = false; };
      };
    };
}
