{
  den,
  inputs,
  lib,
  ...
}:
{
  flake-file.inputs = {
    fromYaml.follows = "stylix/base16/fromYaml";
    t3code-sums = {
      url = "file+https://github.com/pingdotgg/t3code/releases/latest/download/SHA256SUMS";
      flake = false;
    };
    t3code-linux = {
      url = "file+https://github.com/pingdotgg/t3code/releases/latest/download/latest-linux.yml";
      flake = false;
    };
  };

  den.aspects.ai.provides.t3code = {
    # The Stylix theme is a style concern, but it follows this application.
    includes = [
      (den.lib.policy.when (
        { user, ... }: user.hasAspect den.aspects.style
      ) den.aspects.style.provides.t3code-theme)
    ];

    nixos = { pkgs, ... }: {
      nixpkgs.overlays = [
        (final: _: {
          t3code = if final.stdenv.hostPlatform.isx86_64 then final.t3code-desktop else final.t3code-cli;
          inherit
            (final.callPackage ../../_packages/t3code.nix {
              fromYaml = import (inputs.fromYaml + "/fromYaml.nix") { inherit lib; };
              sums = inputs.t3code-sums;
              linux = inputs.t3code-linux;
            })
            t3code-cli
            t3code-desktop
            ;
        })
      ];
      # The server downloads chrome-headless-shell at runtime.
      programs.nix-ld.enable = true;
      programs.nix-ld.libraries = with pkgs; [
        alsa-lib
        at-spi2-core
        dbus
        expat
        glib
        libgbm
        libgcc
        libx11
        libxcb
        libxcomposite
        libxdamage
        libxext
        libxfixes
        libxkbcommon
        libxrandr
        nspr
        nss
        systemdLibs
      ];
    };

    homeManager =
      {
        lib,
        osConfig,
        pkgs,
        config,
        ...
      }:
      let
        bashEnv = pkgs.writeText "t3code-bash-env" ''
          # Pass through launcher scripts and activate once in the command shell.
          [[ -n ''${BASH_EXECUTION_STRING-} ]] || return 0
          unset BASH_ENV
          # direnv sets DIRENV_WATCHES before it starts Bash to evaluate an .envrc.
          [[ -v DIRENV_WATCHES && ! -v DIRENV_DIR ]] && return 0
          # Even a blocked .envrc can emit the commands to unload the previous directory.
          eval "$(${lib.getExe config.programs.direnv.package} export bash)"
        '';

        antigravity = {
          driver = "antigravity";
          enabled = true;
          config = {
            enabled = true;
            binaryPath = lib.getExe pkgs.antigravity-cli;
          };
        };

        # Both Codex instances share one CODEX_HOME for settings and
        # models; the second account keeps its auth in the shadow home.
        codex = {
          driver = "codex";
          enabled = true;
          config = {
            enabled = true;
            binaryPath = "codex";
            homePath = "${config.xdg.configHome}/codex";
          };
        };

        subscriptions = {
          inherit antigravity codex;

          antigravity_2 = antigravity // {
            displayName = "Antigravity 2";
          };

          codex_2 = lib.recursiveUpdate codex {
            displayName = "2";
            config = {
              setupMode = "existing";
              shadowHomePath = "${config.xdg.configHome}/codex-ubritos1";
            };
          };
        };

        providerInstances = subscriptions // {
          opencode = {
            driver = "opencode";
            enabled = true;
            config = {
              enabled = true;
              binaryPath = lib.getExe pkgs.opencode;
            };
          };
        };

        modelPolicy = pkgs.writeText "t3code-model-policy.json" (
          builtins.toJSON {
            instances = lib.mapAttrs (id: instance: {
              inherit (instance) driver;
              subscription = builtins.hasAttr id subscriptions;
            }) providerInstances;
            minQualityRatio = 0.55;
            # USD per million tokens for a 3:1 mix of input and output.
            maxCost = 2;
          }
        );
        modelCommand = "${pkgs.util-linux}/bin/flock --no-fork ${config.home.homeDirectory}/.t3/model-ranking.lock ${lib.getExe pkgs.nodejs} ${./t3code-model-hides.mjs} ${modelPolicy} ${config.programs.t3code.package}/bin/t3";
      in
      {
        home.file.".t3/workflows/model-role.ts".source = ./t3code-model-role.ts;
        xdg.configFile."t3code/model-policy.json".source = modelPolicy;
        home.activation.t3codeModelHides = lib.hm.dag.entryAfter [ "t3codeSettingsActivation" ] ''
          run ${modelCommand}
        '';

        # Health probes rewrite the same files as model changes. A burst of
        # path activations can hit systemd's start limit and stop updates.
        systemd.user.timers.t3code-model-visibility = {
          Unit.Description = "Periodically reconcile T3 model visibility";
          Timer = {
            OnActiveSec = "1min";
            OnCalendar = "*:0/15";
          };
          Install.WantedBy = [ "timers.target" ];
        };

        systemd.user.services.t3code-model-visibility = {
          Unit = {
            Description = "Reconcile T3 model visibility";
            ConditionPathExists = "%h/.t3/userdata/settings.json";
          };
          Service = {
            Type = "oneshot";
            ExecStart = "${modelCommand} --watch";
          };
        };

        # Recover T3 threads and their attachments. A new provider session can
        # consume that history without restoring native session stores or login files.
        home.backup.paths = [
          ".t3/workflows"
          ".t3/userdata/statev2.sqlite"
          ".t3/userdata/statev2.sqlite-wal"
          ".t3/userdata/statev2.sqlite-journal"
          ".t3/userdata/attachments"
          ".t3/userdata/environment-id"
          ".t3/userdata/settings.json"
          ".t3/userdata/client-settings.json"
          ".t3/userdata/keybindings.json"
          ".t3/userdata/themes"
          ".config/opencode/opencode.jsonc"
          ".config/opencode/plugins"
          ".config/codex/config.toml"
        ];
        home.backup.excludes = [
          ".config/opencode/plugins/*.hm-backup"
          ".config/opencode/plugins/*.hold"
        ];

        programs.codex = {
          enable = true;
          package = null;
          mutableSettings = true;
          settings.apps."connector_76869538009648d5b282a4bb21c3d157".enabled = false;
          settings.features.omit_skill_descriptions = false;
        };

        programs.opencode = {
          enable = true;
          package = null;
          mutableSettings = true;
          settings = {
            disabled_providers = [ "opencode-go" ];
            permission = {
              "*" = {
                "*" = "allow";
              };
              "browse_*" = {
                "*" = "ask";
              };
            };
          };
        };

        programs.direnv.config.whitelist.prefix = [ "${config.home.homeDirectory}/.t3/worktrees/nix/" ];

        programs.t3code = {
          enable = true;
          enableMcpIntegration = true;
          package = lib.mkDefault pkgs.t3code-desktop;

          userSettings.providerInstances = providerInstances;
          userSettings.usageHistoryRetentionDays = 365;

          server.enable = true;
          server.extraArgs = [ "--lan" ];
        };

        systemd.user.services.t3code.Service.EnvironmentFile = [
          (pkgs.writeText "t3code-environment" ''
            CODEX_HOME=${config.xdg.configHome}/codex
            ${lib.optionalString config.programs.direnv.enable "BASH_ENV=${bashEnv}"}
          '')
          osConfig.sops.secrets.instaboxEnv.path
        ];
      };
  };

  # Desktop-session half of Connect: the launcher and the t3code:// handler
  # only matter where a graphical browser runs. Hosts pick this up through
  # aspect composition (den.aspects.desktop) instead of a capability flag.
  den.aspects.ai.provides.t3code-connect-desktop.homeManager =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      launcher = pkgs.writeShellScriptBin "t3code-desktop-connect" ''
        export CODEX_HOME=${lib.escapeShellArg config.home.sessionVariables.CODEX_HOME}
        export T3CODE_DESKTOP_LAUNCHER_PATH="$0"
        # Electron delivers the link to the running instance, but Niri can leave Firefox focused.
        if [[ -n "''${NIRI_SOCKET:-}" && $1 =~ ^t3code://threads/[A-Za-z0-9_-]+/([A-Za-z0-9_.-]|%[[:xdigit:]]{2})+$ ]]; then
          window=$(${pkgs.niri}/bin/niri msg --json windows |
            ${pkgs.jq}/bin/jq -r 'map(select(.app_id == "com.t3tools.T3Code")) | select(length == 1) | .[0].id')
          if [[ -n "$window" ]]; then
            ${pkgs.niri}/bin/niri msg action focus-window --id "$window"
          fi
        fi
        exec ${lib.getExe' config.programs.t3code.package "t3code-desktop"} "$@"
      '';
    in
    {
      home.packages = [ launcher ];

      systemd.user.services.t3code = {
        Unit.After = [ "graphical-session.target" ];
        Install.WantedBy = lib.mkForce [ "graphical-session.target" ];
      };

      # Browsers resolve URL schemes through GIO, which only consults
      # `mimeinfo.cache` associations when `mimeapps.list` names a default.
      xdg.mimeApps = {
        enable = true;
        defaultApplications."x-scheme-handler/t3code" = "t3code.desktop";
      };

      xdg.desktopEntries.t3code = {
        name = "T3 Code (Alpha)";
        exec = "t3code-desktop-connect %U";
        icon = "t3code";
        settings.StartupWMClass = "t3code";
        categories = [ "Development" ];
        mimeType = [ "x-scheme-handler/t3code" ];
      };
    };
}
