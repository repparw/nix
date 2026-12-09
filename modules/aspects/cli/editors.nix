{
  den,
  pkgs,
  config,
  ...
}:
{
  den.aspects.editors = {
    homeManager =
      {
        pkgs,
        config,
        lib,
        ...
      }:
      let
        hasNixvim = pkgs ? repparw-neovim;
        editor = if hasNixvim then "nvim" else "vim";
        nvim = pkgs.repparw-neovim.extend (config.stylix.targets.nixvim.exportedModule or { });
      in
      {
        home.sessionVariables = {
          EDITOR = editor;
          VISUAL = "$EDITOR";
        }
        // lib.optionalAttrs hasNixvim {
          MANPAGER = "nvim +Man!";
        };

        home.packages =
          lib.optional hasNixvim nvim
          ++ (with pkgs; [
            curl
            wget
            jq
            libnotify
            nodejs_24

            unzip
            trashy
            tree
            ffmpeg
            imagemagick
            less

            fastfetch
            tlrc

            pdfgrep
            catdoc
          ])
          ++ [
            (pkgs.writeShellApplication {
              name = "hotswap";
              text = ''
                if [ $# -eq 0 ]; then
                  echo "Usage: hotswap <file>"
                  exit 1
                fi

                file="$1"

                if [ ! -e "$file" ]; then
                  echo "Error: File '$file' does not exist"
                  exit 1
                fi

                if [ ! -L "$file" ]; then
                  echo "File is not a symlink, nothing to do"
                  exit 1
                fi

                target="$(readlink -f "$file")"
                temp="$(mktemp)"

                cp "$target" "$temp"

                if ${editor} "$temp"; then
                  rm "$file"
                  mv "$temp" "$file"
                  echo "Saved."
                else
                  rm "$temp"
                  echo "Edit canceled."
                fi
              '';
            })
          ];
      };
  };
}
