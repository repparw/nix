{
  lib,
  ...
}:
{
  den.aspects.gui.provides.guiApps = {
    nixos =
      { pkgs, ... }:
      {
        programs = {
          gnome-disks.enable = true;
        };
        environment.systemPackages = [ pkgs.qalculate-gtk ];
      };

    homeManager =
      {
        config,
        pkgs,
        ...
      }:
      let
        vscodeOpen =
          pkgs.writers.writePython3Bin "vscode-open"
            {
              flakeIgnore = [
                "E203"
                "E501"
                "W503"
              ];
            }
            (
              builtins.replaceStrings
                [
                  "@mosh@"
                  "@nvim@"
                  "@terminalExec@"
                ]
                [
                  (lib.getExe' pkgs.mosh "mosh")
                  (lib.getExe config.programs.neovim.finalPackage)
                  (lib.getExe pkgs.xdg-terminal-exec)
                ]
                (builtins.readFile ./vscode_open.py)
            );
      in
      {
        home.backup.paths = [
          ".config/godot"
          ".config/discord/settings.json"
        ];

        home.packages =
          with pkgs;
          [
            discord
            godot
            tasks-org
            zapfast
          ]
          ++ [ vscodeOpen ];

        gtk.enable = true;

        xdg.mimeApps.enable = true;
        xdg.mimeApps.defaultApplications = {
          "text/english" = "nvim.desktop";
          "text/plain" = "nvim.desktop";
          "text/x-makefile" = "nvim.desktop";
          "text/x-c++hdr" = "nvim.desktop";
          "text/x-c++src" = "nvim.desktop";
          "text/x-chdr" = "nvim.desktop";
          "text/x-csrc" = "nvim.desktop";
          "text/x-java" = "nvim.desktop";
          "text/x-moc" = "nvim.desktop";
          "text/x-pascal" = "nvim.desktop";
          "text/x-tcl" = "nvim.desktop";
          "text/x-tex" = "nvim.desktop";
          "application/x-shellscript" = "nvim.desktop";
          "text/x-c" = "nvim.desktop";
          "text/x-c++" = "nvim.desktop";
          "x-scheme-handler/vscode" = "vscode-open.desktop";
        };
        xdg.desktopEntries.vscode-open = {
          name = "Neovim (VS Code URL handler)";
          comment = "Open vscode:// links in Neovim inside the terminal";
          exec = "${lib.getExe vscodeOpen} %u";
          # Keep terminal = false and wrap with xdg-terminal-exec until
          # xdg-utils 1.3.0 lands in nixpkgs (1.2.1 ignores Terminal=true in
          # open_generic; fixed upstream in MR !160 / MR !175, tracked in #286).
          terminal = false;
          noDisplay = true;
          categories = [
            "Development"
            "TextEditor"
          ];
          mimeType = [ "x-scheme-handler/vscode" ];
        };
        xdg.terminal-exec = {
          enable = true;
          settings.default = [ "foot.desktop" ];
        };
        xdg.desktopEntries.foot = {
          name = "Foot";
          genericName = "Terminal";
          comment = "A wayland native terminal emulator";
          exec = lib.getExe config.programs.foot.package;
          icon = "foot";
          terminal = false;
          categories = [
            "System"
            "TerminalEmulator"
          ];
          settings = {
            Keywords = "shell;prompt;command;commandline;";
            X-TerminalArgExec = "-e";
            X-TerminalArgAppId = "--app-id";
            X-TerminalArgHold = "--hold";
            X-TerminalArgTitle = "--title";
            X-TerminalArgDir = "--working-directory";
          };
        };

        programs = {
          foot = {
            enable = true;
            settings = {
              colors-dark.blur = true;
            };
          };

          imv = {
            enable = true;
            settings = {
              binds = {
                "<comma>" = "prev";
                "<period>" = "next";
              };
            };
          };

          element-desktop = {
            enable = true;
          };
        };

      };

  };
}
