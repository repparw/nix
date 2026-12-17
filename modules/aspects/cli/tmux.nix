{
  den,
  pkgs,
  lib,
  ...
}:
{
  den.aspects.tmux = {
    homeManager =
      { pkgs, lib, ... }:
      {
        home.backup.paths = [ ".local/share/tmux/resurrect" ];

        programs.tmux = {
          enable = true;
          historyLimit = 10000;
          prefix = "C-a";
          mouse = true;
          baseIndex = 1;
          newSession = true;
          keyMode = "vi";
          plugins = with pkgs.tmuxPlugins; [
            {
              plugin = power-theme;
              extraConfig = ''
                set -g @tmux_power_theme 'everforest'
                set -g @tmux_power_date_format '%F'
                set -g @tmux_power_time_format '%H:%M'
                set -g @tmux_power_date_icon ' '
                set -g @tmux_power_time_icon ' '
                set -g @tmux_power_user_icon ' '
                set -g @tmux_power_session_icon ' '
                set -g @tmux_power_right_arrow_icon     ' '
                set -g @tmux_power_left_arrow_icon      ' '
              '';
            }
            {
              plugin = resurrect;
              extraConfig = ''set -g @resurrect-dir "$XDG_DATA_HOME/tmux/resurrect" '';
            }
            {
              plugin = continuum;
              extraConfig = ''
                set -g @continuum-restore 'on'
              '';
            }

            pain-control

            vim-tmux-navigator
            yank
          ];
          extraConfig = ''
            set -g set-clipboard on
            # mosh-server accepts only the 'c' (CLIPBOARD) OSC52 selector and
            # drops PRIMARY; force it via the Ms terminfo so yank reaches the
            # local clipboard over mosh (mobile-shell/mosh#1054 discussion).
            set -ga terminal-overrides ",xterm-256color:Ms=\\E]52;c;%p2%s\\7"

            bind-key @ command-prompt -p "create pane from:" "join-pane -s ':%%'"

            bind -n M-H previous-window
            bind -n M-L next-window

            set-option -g update-environment "DISPLAY WAYLAND_DISPLAY SSH_AUTH_SOCK"

            bind-key -T copy-mode-vi v send-keys -X begin-selection
            bind-key -T copy-mode-vi C-v send-keys -X rectangle-toggle
            bind-key -T copy-mode-vi y send-keys -X copy-selection-and-cancel

            bind '"' split-window -v -c "#{pane_current_path}"
            bind % split-window -h -c "#{pane_current_path}"

            bind C-l send-keys 'C-l'
          '';
        };
      };
  };
}
