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

    nixos = { config, pkgs, ... }: {
      sops.secrets.munitoApiKey =
        let
          host = config.networking.hostName;
          sopsFile = ../../../secrets + "/${host}/munito.sops.yaml";
        in
        lib.mkIf
          (
            builtins.elem host [
              "alpha"
              "epsilon"
            ]
            && builtins.pathExists sopsFile
          )
          {
            inherit sopsFile;
            owner = config.users.users.repparw.name;
          };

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
            # A distinct ID avoids importing the built-in catalog, including paid models.
            provider.munito-free = lib.mkIf (osConfig.sops.secrets ? munitoApiKey) {
              npm = "@ai-sdk/openai-compatible";
              name = "Munito (Free)";
              options = {
                baseURL = "https://api.eu.munito.ai/inference/v1";
                apiKey = "{file:${osConfig.sops.secrets.munitoApiKey.path}}";
              };
              models."deepseek-ai/deepseek-v4.1-flash-1214" = {
                name = "DeepSeek V4.1 Flash 1214";
                # Free tier counts prompt and completion together.
                limit = {
                  context = 256000;
                  output = 8192;
                };
              };
            };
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

        # Use with OPENCODE_CONFIG and --standalone for Munito-only tasks.
        # Applying this policy globally would block the other specialists.
        xdg.configFile."opencode/munito-only.json" = lib.mkIf (osConfig.sops.secrets ? munitoApiKey) {
          text = builtins.toJSON {
            model = "munito-free/deepseek-ai/deepseek-v4.1-flash-1214";
            provider = { inherit (config.programs.opencode.settings.provider) munito-free; };
            policies = [
              {
                action = "provider.use";
                resource = "*";
                effect = "deny";
              }
              {
                action = "provider.use";
                resource = "munito-free";
                effect = "allow";
              }
            ];
          };
        };

        programs.direnv.config.whitelist.prefix = [ "${config.home.homeDirectory}/.t3/worktrees/nix/" ];

        programs.t3code = {
          enable = true;
          enableMcpIntegration = true;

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

  den.aspects.ai.provides.t3code-connect-desktop.homeManager =
    { lib, ... }:
    {
      systemd.user.services.t3code = {
        Unit.After = [ "graphical-session.target" ];
        Install.WantedBy = lib.mkForce [ "graphical-session.target" ];
      };

      xdg.mimeApps.defaultApplications."x-scheme-handler/t3code" = "t3code.desktop";
    };
}
