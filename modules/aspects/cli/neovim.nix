{
  den.aspects.neovim = {
    provides.to-users.homeManager =
      { pkgs, ... }:
      {
        programs.neovim = {
          enable = true;
          withPython3 = false;
          withRuby = false;
          plugins = with pkgs.vimPlugins; [
            gitsigns-nvim
            nvim-lspconfig
            nvim-surround
            obsidian-nvim
            snacks-nvim
            (nvim-treesitter.withPlugins (
              p: with p; [
                bash
                json
                lua
                make
                markdown
                markdown_inline
                nix
                regex
                toml
                vim
                vimdoc
                xml
                yaml
              ]
            ))
          ];
          extraPackages = with pkgs; [
            nixd
            ripgrep
          ];
          initLua = builtins.readFile ./neovim.lua;
        };
      };
  };
}
