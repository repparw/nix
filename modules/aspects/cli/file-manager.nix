{ ... }:
{
  den.aspects.file-manager = {
    provides.to-hosts.nixos = {
      services.gvfs.enable = true;
    };

    homeManager =
      { lib, pkgs, ... }:
      let
        sortKeymaps =
          lib.concatMap
            (
              {
                key,
                by,
                linemode ? false,
              }:
              let
                suffix = lib.optionalString linemode " linemode ${by}";
              in
              [
                {
                  on = [
                    "z"
                    key
                  ];
                  run = "sort ${by} --reverse=no${suffix}";
                }
                {
                  on = [
                    "z"
                    (lib.toUpper key)
                  ];
                  run = "sort ${by} --reverse${suffix}";
                }
              ]
            )
            [
              {
                key = "m";
                by = "mtime";
                linemode = true;
              }
              {
                key = "b";
                by = "btime";
                linemode = true;
              }
              {
                key = "e";
                by = "extension";
              }
              {
                key = "a";
                by = "alphabetical";
              }
              {
                key = "n";
                by = "natural";
              }
              {
                key = "s";
                by = "size";
                linemode = true;
              }
            ];
      in
      {
        services.udiskie = {
          enable = true;
          tray = "never";
          settings.device_config = [
            {
              id_label = "seagate";
              ignore = true;
            }
          ];
        };

        programs = {
          yazi = {
            enable = true;
            shellWrapperName = "y";
            plugins = {
              inherit (pkgs.yaziPlugins) smart-enter;
              inherit (pkgs.yaziPlugins) jump-to-char;
            };
            settings = {
              opener = {
                open = [
                  {
                    run = ''xdg-open "$1"'';
                    orphan = true;
                  }
                ];
              };
            };
            keymap = {
              mgr.prepend_keymap = [
                {
                  on = [ "l" ];
                  run = "plugin smart-enter";
                }
                {
                  on = [ "f" ];
                  run = "plugin jump-to-char";
                }
                {
                  on = [ "<C-p>" ];
                  run = "plugin fzf";
                }
                {
                  on = [ "!" ];
                  run = "shell '$SHELL' --block";
                }
              ]
              ++ sortKeymaps
              ++ [
                {
                  on = [
                    "z"
                    "r"
                  ];
                  run = "sort random --reverse=no";
                }
              ];
            };
          };
        };
      };
  };
}
