{ ... }:
{
  den.aspects.file-manager = {
    provides.to-hosts.nixos = {
      services.gvfs.enable = true;
    };

    homeManager =
      { lib, pkgs, ... }:
      let
        sortPair =
          key: by:
          let
            suffix = lib.optionalString (lib.elem by [
              "mtime"
              "btime"
              "size"
            ]) " linemode ${by}";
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
          ];

        sortKeymaps =
          sortPair "m" "mtime"
          ++ sortPair "b" "btime"
          ++ sortPair "e" "extension"
          ++ sortPair "a" "alphabetical"
          ++ sortPair "n" "natural"
          ++ sortPair "s" "size";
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
