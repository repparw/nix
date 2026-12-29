{
  lib,
  ...
}:
{
  den.aspects.gui.provides.niri = {
    nixos =
      { pkgs, ... }:
      {
        nixpkgs.overlays = [
          (final: prev: {
            ndrop = final.callPackage ../../_packages/ndrop.nix { };
            wshowkeys = prev.wshowkeys.overrideAttrs (old: {
              src = prev.fetchFromGitHub {
                owner = "repparw";
                repo = "wshowkeys";
                rev = "52d1191cc250d3a24b83f77ce23f23d498c23bb3";
                hash = "sha256-BkmB+/oG0tsAbvAjkoEAJxObjvg+mCENhM4EHDDXQAI=";
              };
            });

          })
        ];

        programs.niri.enable = lib.mkDefault true;
        programs.wshowkeys.enable = true;

        # KDE Connect's remote-input (mouse/keyboard from a phone) needs a
        # portal backend that implements RemoteDesktop on wlroots compositors.
        # The GNOME portal backend does not implement RemoteDesktop on Niri,
        # so use Luminous for that interface only.
        xdg.portal.extraPortals = [ pkgs.xdg-desktop-portal-luminous ];
        xdg.portal.config.niri."org.freedesktop.impl.portal.RemoteDesktop" = "luminous";

        environment.etc."xdg/xdg-desktop-portal-luminous/config.toml".text = ''
          remote_permission_check = false
          screenshot_permission_check = false
        '';
      };

    homeManager =
      {
        config,
        osConfig,
        pkgs,
        ...
      }:
      let
        titledAction = title: action: {
          _props.hotkey-overlay-title = title;
          ${action} = { };
        };
        screenshotAction = title: action: props: {
          _props.hotkey-overlay-title = title;
          ${action}._props = props // {
            send-notification = false;
          };
        };
        screenshotArea = screenshotAction "Screenshot Area" "screenshot" {
          show-pointer = false;
        };
        # A cast shows whatever is behind a hidden overlay.
        hideFromScreencast = {
          _args = [ "screencast" ];
          _props.kind = "hide";
        };
        titledSpawn = title: command: {
          _props.hotkey-overlay-title = title;
          spawn = command;
        };
        spawn = command: { spawn = command; };
        noRepeat =
          bind:
          bind
          // {
            _props = (bind._props or { }) // {
              repeat = false;
            };
          };
        lockedPlayerctl = title: action: {
          _props = {
            allow-when-locked = true;
            hotkey-overlay-title = title;
          };
          spawn = [
            "playerctl"
            action
          ];
        };
        shell = osConfig.users.users.${config.home.username}.shell;
        shellTerm =
          title: args: cmd:
          titledSpawn title (
            [ "xdg-terminal-exec" ]
            ++ args
            ++ [
              "--"
              (if lib.isDerivation shell then "${shell}${shell.shellPath}" else shell)
              "-ic"
              cmd
            ]
          );
      in
      {
        home.packages = with pkgs; [
          ndrop
          teleprompter

          (writeShellApplication {
            name = "grabtext";
            runtimeInputs = [
              grim
              gnugrep
              slurp
              tesseract
              wl-clipboard
            ];
            text = ''
              if wl-paste --list-types | grep -q '^image/'; then
                cmd=(wl-paste --type image/png)
              else
                geom=$(slurp -b "#ff000040" -c "#ff0000ff" -w 2) || exit 0
                cmd=(grim -g "$geom" -t png -)
              fi
              "''${cmd[@]}" | tesseract stdin stdout -l "''${TESSERACT_LANGS:-eng}" | wl-copy
            '';
          })

          (writeShellApplication {
            name = "niri-open-latest-note";
            runtimeInputs = [
              coreutils
              findutils
            ];
            text = builtins.readFile ./niri-open-latest-note.sh;
          })

          (writeShellApplication {
            name = "niri-swap-active-monitor-windows";
            runtimeInputs = [
              niri
              jq
            ];
            text = builtins.readFile ./niri-swap-active-monitor-windows.sh;
          })
        ];

        wayland.windowManager.niri = {
          enable = true;
          package = pkgs.niri;
          systemd.enable = false;
          portalPackage = null;
          settings = {
            screenshot-path = "${config.home.homeDirectory}/Pictures/ss/screenshot-%Y-%m-%d_%H-%M-%S.png";
            prefer-no-csd = { };

            input = {
              keyboard = {
                xkb = {
                  layout = "us";
                  variant = "altgr-intl";
                };
                repeat-delay = 300;
                repeat-rate = 50;
              };
              mouse = {
                accel-speed = 0.0;
                accel-profile = "flat";
              };
              focus-follows-mouse._props.max-scroll-amount = "10%";
            };

            gestures.hot-corners.off = { };

            layout = {
              always-center-single-column = { };
              center-focused-column = "never";
              empty-workspace-above-first = { };
              fullscreen-backdrop-color = "transparent";
              default-column-display = "tabbed";
              tab-indicator.hide-when-single-tab = { };
              default-column-width.proportion = 0.5;
              gaps = 1;
              border.off = { };
              focus-ring.width = 1;
            };

            cursor = {
              xcursor-theme = "BreezeX-RosePine-Linux";
              xcursor-size = 24;
            };
            overview.backdrop-color = "#141414";
            hotkey-overlay = {
              skip-at-startup = { };
              hide-not-bound = { };
            };

            binds = {
              "Mod+Return" = titledSpawn "Terminal" [ "xdg-terminal-exec" ];
              "Mod+W" = titledAction "Close Window" "close-window";
              "Mod+Space" = titledSpawn "App Launcher" [
                "vicinae"
                "toggle"
              ];
              "Mod+Shift+Space" = titledSpawn "Browser" [ "firefox" ];

              "Mod+B" = titledSpawn "Bluetooth Toggle" [ "bttoggle" ];
              "Mod+C" = titledSpawn "WhatsApp (ZapFast)" [ "zapfast" ];
              "Mod+D" = noRepeat (titledSpawn "Dictate" [ "hex-toggle" ]);
              "Mod+Ctrl+D" = titledSpawn "Open Hex" [
                "hex"
                "app"
              ];
              "Mod+Shift+D" = noRepeat {
                _props.hotkey-overlay-title = "Meeting Transcripts";
                spawn-sh = [ "hex start && hex window show meetings" ];
              };
              "Mod+Shift+V" = titledSpawn "Send Clipboard or Files to Phone" [
                "kdeconnect-send-clipboard"
              ];
              "Mod+E" = titledSpawn "File Manager (Terminal)" [
                "xdg-terminal-exec"
                "--app-id=filemanager"
                "--"
                "yazi"
              ];
              "Mod+Shift+E" = titledSpawn "File Manager (GUI)" [ "nautilus" ];
              "Mod+F" = titledAction "Maximize" "maximize-window-to-edges";
              "Mod+Alt+F" = titledAction "Toggle Floating" "toggle-window-floating";
              "Mod+Ctrl+F" = titledAction "Toggle Focus Floating" "switch-focus-between-floating-and-tiling";
              "Mod+G" = titledSpawn "T3 Code" [ "t3code-desktop-connect" ];
              "Mod+Shift+G" = titledSpawn "T3 SnapShot" [
                (lib.getExe' pkgs.glib "gdbus")
                "call"
                "--session"
                "--dest"
                "com.t3tools.T3Code.SnapShot"
                "--object-path"
                "/com/t3tools/SnapShot"
                "--method"
                "com.t3tools.SnapShot.Capture"
              ];
              "Mod+M" = titledSpawn "Spotifast" [ "spotifast" ];
              "Mod+N" = titledSpawn "Notes (Neovim)" [
                "xdg-terminal-exec"
                "--app-id=notes"
                "--"
                "niri-open-latest-note"
              ];
              "Mod+P" = titledSpawn "Teleprompter" [ "teleprompter" ];
              "Mod+S" = titledSpawn "Scrcpy" [
                "sh"
                "-c"
                "SDL_RENDER_DRIVER=opengl scrcpy --select-tcpip -S"
              ];
              "Mod+T" = shellTerm "Top" [ ] "top";
              "Mod+Alt+T" = titledSpawn "Grab Text" [ "grabtext" ];
              "Mod+V" = titledSpawn "Clipboard" [
                "vicinae"
                "vicinae://launch/clipboard/history"
              ];
              "Mod+X" =
                if osConfig.networking.hostName == "alpha" then
                  titledSpawn "Listo" [
                    "vicinae"
                    "vicinae://launch/@repparw/tasks-extension/tasks"
                  ]
                else
                  titledSpawn "Tasks" [ "tasks-org" ];
              "Mod+Y" = titledSpawn "YouTube" [ "helium-youtube" ];
              "Mod+Z" = titledSpawn "MPV Clipboard" [ "mpvclip" ];

              "Ctrl+Alt+Shift+A" = spawn [
                (lib.getExe osConfig.programs.steam.package)
                "steam://open/bigpicture"
              ];
              "Ctrl+Alt+Shift+E" = spawn [ "Discord" ];
              "Ctrl+Alt+Shift+F" = spawn [
                "wpctl"
                "set-source-mute"
                "@DEFAULT_SOURCE@"
                "toggle"
              ];
              "Ctrl+Alt+Shift+G" = noRepeat (spawn [
                "work-timer"
                "work-toggle"
              ]);
              "Ctrl+Alt+Shift+H" = noRepeat (spawn [
                "work-timer"
                "break-toggle"
              ]);

              "Mod+H" = titledAction "Focus Left" "focus-column-or-monitor-left";
              "Mod+J" = titledAction "Focus Down" "focus-window-or-workspace-down";
              "Mod+K" = titledAction "Focus Up" "focus-window-or-workspace-up";
              "Mod+L" = titledAction "Focus Right" "focus-column-or-monitor-right";
              "Mod+Tab" = titledAction "Focus Next Monitor" "focus-monitor-next";
              "Mod+Shift+Tab" = titledAction "Move Window to Next Monitor" "move-window-to-monitor-next";
              "Mod+Alt+Tab" = titledSpawn "Swap Active Monitor Windows" [ "niri-swap-active-monitor-windows" ];

              "Mod+Shift+H".move-column-left-or-to-monitor-left = { };
              "Mod+Shift+J".move-window-down-or-to-workspace-down = { };
              "Mod+Shift+K".move-window-up-or-to-workspace-up = { };
              "Mod+Shift+L".move-column-right-or-to-monitor-right = { };
              "Mod+Ctrl+H".consume-or-expel-window-left = { };
              "Mod+Ctrl+L".consume-or-expel-window-right = { };

              "Mod+Alt+L" = {
                _props = {
                  allow-when-locked = true;
                  hotkey-overlay-title = "Lock screen and turn off monitors";
                };
                spawn-sh = "loginctl lock-session && sleep 3 && niri msg action power-off-monitors";
              };
              "Mod+U" = shellTerm "Update System" [ "--hold" ] "nrsu";
              "Mod+R" = shellTerm "Raspberry Pi" [ ] "rpi";
              "Mod+Alt+R" = shellTerm "VPS" [ ] "eps";
              "Mod+Comma" = titledSpawn "Show Layout" [
                "ndrop"
                "-c"
                "imv"
                "imv"
                "${config.home.homeDirectory}/Projects/totem/layout/totem.svg"
              ];
              "Mod+Period" = titledSpawn "Show Keys" [
                "sh"
                "-c"
                "pkill wshowkeys || wshowkeys -a bottom -m 108 -b 000000BB"
              ];

              Print = screenshotAction "Screenshot Screen" "screenshot-screen" { };
              "Mod+Print" = screenshotAction "Screenshot Window" "screenshot-window" { };
              "Mod+Shift+Print" = screenshotArea;
              # The MX Vertical sends Ctrl+Shift+Print. Hold Mod to draw instead.
              "Ctrl+Shift+Print" = screenshotArea;
              "Mod+Ctrl+Shift+Print" = noRepeat (titledSpawn "Annotate with Pen" [ "hex-annotate-toggle" ]);

              XF86AudioPlay = lockedPlayerctl "Play/Pause" "play-pause";
              XF86AudioPause = lockedPlayerctl "Play/Pause" "play-pause";
              XF86AudioNext = lockedPlayerctl "Next Track" "next";
              XF86AudioPrev = lockedPlayerctl "Previous Track" "previous";
              MouseForward = titledAction "Toggle Overview" "toggle-overview";
              "Mod+Shift+Slash" = titledAction "Show Hotkeys" "show-hotkey-overlay";
            };

            _children = [
              {
                window-rule = {
                  match._props.app-id = "^io[.]github[.]nokse22[.]teleprompter$";
                  block-out-from = hideFromScreencast;
                  open-floating = true;
                  open-on-output = "DP-1";
                  default-column-width.fixed = 600;
                  default-window-height.fixed = 360;
                  default-floating-position._props = {
                    x = 0;
                    y = 0;
                    relative-to = "top";
                  };
                };
              }
              {
                layer-rule = {
                  match._props.namespace = "^ashell-toast-layer$";
                  block-out-from = hideFromScreencast;
                };
              }
              {
                output = {
                  _args = [ "DP-1" ];
                  mode = "1920x1080";
                  position._props = {
                    x = 0;
                    y = 0;
                  };
                  variable-refresh-rate._props.on-demand = true;
                };
              }
              {
                output = {
                  _args = [ "HDMI-A-1" ];
                  position._props = {
                    x = -1920;
                    y = 0;
                  };
                };
              }
              {
                window-rule = {
                  match._props.app-id = "firefox";
                  opacity = 1.0;
                };
              }
              {
                window-rule._children = [
                  { match._props.title = "^(Picture-in-Picture|Picture in picture)$"; }
                  { match._props.title = "(video1 - mpv)"; }
                  { open-floating = true; }
                  { open-focused = false; }
                  {
                    default-floating-position._props = {
                      x = 10;
                      y = 10;
                      relative-to = "bottom-right";
                    };
                  }
                  { default-column-width.fixed = 600; }
                  { default-window-height.fixed = 338; }
                ];
              }
              {
                window-rule = {
                  match._props = {
                    app-id = "^steam$";
                    title = "^Steam Big Picture Mode$";
                  };
                  open-fullscreen = true;
                  open-on-output = "DP-1";
                };
              }
              {
                window-rule = {
                  match._props.app-id = "^(steam_app_.*)$";
                  open-fullscreen = true;
                  variable-refresh-rate = "fullscreen-only";
                  open-on-output = "DP-1";
                };
              }
              {
                window-rule = {
                  # Must match the app-id Chromium derives from the --app
                  # launch URL (native Wayland ignores --class). The
                  # helium-youtube launcher in browser.nix always creates the
                  # window with --app=https://www.youtube.com and navigates
                  # later watch URLs in place over CDP (--remote-debugging-port=0),
                  # so the id stays chrome-www.youtube.com__-Default.
                  match._props.app-id = "chrome-www.youtube.com__-Default";
                  open-on-output = "HDMI-A-1";
                  open-maximized-to-edges = true;
                };
              }
              {
                window-rule = {
                  match._props.app-id = "MainKt";
                  open-fullscreen = true;
                };
              }
            ];
          };
        };

        services.wpaperd.enable = true;

        xdg.configFile."fuzzel/fuzzel.ini".text = ''
          [main]
          terminal = ${lib.getExe pkgs.xdg-terminal-exec} --
        '';
      };
  };
}
