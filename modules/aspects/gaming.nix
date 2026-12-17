{
  den,
  ...
}:
{
  den.aspects.gaming = {
    nixos =
      { pkgs, ... }:
      let
        gamingEnvironment = {
          PROTON_FSR4_UPGRADE = "1";
        };

        heroicSteam = pkgs.runCommand "heroic-steam" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
          mkdir -p $out/bin
          makeWrapper ${pkgs.heroic}/bin/heroic $out/bin/heroic \
            --run 'if [ "''${SteamClientLaunch:-}" = 1 ]; then export SDL_GAMECONTROLLER_IGNORE_DEVICES=0xdead/0xbeef; fi'
        '';
      in
      {
        nixpkgs.overlays = [
          (_final: prev: {
            heroic = prev.heroic.override {
              extraEnv = gamingEnvironment;
            };
          })
        ];

        boot.kernelModules = [ "ntsync" ];
        hardware.xpadneo.enable = true;
        programs.steam = {
          enable = true;
          remotePlay.openFirewall = true;
          localNetworkGameTransfers.openFirewall = true;
          package = pkgs.steam.override {
            extraEnv = gamingEnvironment;
            extraBwrapArgs = [
              "--tmpfs /mnt"
              "--tmpfs /home/containers/media"
            ];
          };
          extraPackages = [ heroicSteam ];
        };
        environment.systemPackages = with pkgs; [
          heroic
        ];

        services.udev.extraRules = ''
          SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="Churrosoft Deck-8 System Control", ENV{ID_INPUT_JOYSTICK}=""

          # Remove the kernel deadzone and fuzz from 8BitDo Hall effect sticks.
          # https://web.archive.org/web/20260508175350/https://old.reddit.com/r/linux_gaming/comments/1t75mmu/why_your_tmrhall_effect_sticks_might_feel_off_on/okmje9v/
          ATTRS{idVendor}=="2dc8", ATTRS{idProduct}=="310a", RUN+="${pkgs.linuxConsoleTools}/bin/evdev-joystick --evdev /dev/input/%k --deadzone 0 --fuzz 0"
        '';
      };
    provides.to-users.homeManager =
      { config, pkgs, ... }:
      let
        games = "${config.home.homeDirectory}/Games";
        saves = "Games/savegames";
        archive = "${config.home.homeDirectory}/${saves}/ludusavi";
      in
      {
        services.ludusavi = {
          enable = true;
          frequency = "*-*-* 00:15:00";
          settings = {
            roots = [
              {
                store = "other";
                path = games;
              }
              {
                store = "other";
                path = "${games}/Heroic";
              }
              {
                store = "heroic";
                path = "${config.xdg.configHome}/heroic";
              }
            ];
            backup.path = archive;
            restore.path = archive;
            cloud.synchronize = false;

            # This checkout sets BB_DATA_DIR outside the packaged port's default.
            customGames = [
              {
                name = "Bloodborne (bbport)";
                integration = "extend";
                files = [
                  "${games}/bbport/source/data/user/savedata"
                  "${games}/bbport/source/data/bbport.ini"
                  "${config.xdg.configHome}/bbport-launcher/settings.json"
                ];
              }
            ];
          };
        };

        home.backup.paths = [
          saves
          # Keep direct coverage until the catalog can recover the existing saves.
          ".config/unity3d"
          ".config/Wasteland3"
          ".config/Loop_Hero"
          ".config/Zelda64Recompiled"
          ".local/share/shadPS4/savedata"
          ".local/share/shadPS4/keys.json"
          ".config/bbport-launcher"
          "Games/bbport/source/data/bbport.ini"
          "Games/bbport/source/data/user"
        ];

        home.file.".local/share/Steam/compatibilitytools.d/GE-Proton".source =
          pkgs.proton-ge-bin.steamcompattool;
        programs.mangohud = {
          enable = true;
          settings = {
            preset = 2;
          };
        };
      };
  };
}
