{
  den,
  inputs,
  lib,
  pkgs,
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

  perSystem = { pkgs, ... }: { packages.opencode = pkgs.opencode; };

  den.aspects.ai.provides.t3code = {
    # The Stylix theme is a style concern, but it follows this application.
    includes = [
      (den.lib.policy.when (
        { user, ... }: user.hasAspect den.aspects.style
      ) den.aspects.style.provides.t3code-theme)
    ];

    provides.to-hosts.nixos = { pkgs, ... }: {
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
        t3Home = "${config.xdg.stateHome}/t3";
        t3HomeRel = lib.removePrefix "${config.home.homeDirectory}/" t3Home;
        jsonFormat = pkgs.formats.json { };
        json5 = pkgs.python3Packages.toPythonApplication pkgs.python3Packages.json5;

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

        providerInstances = {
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

          opencode = {
            driver = "opencode";
            enabled = true;
            config = {
              enabled = true;
              binaryPath = "${config.programs.opencode.package}/bin/opencode";
            };
          };
        };
      in
      {
        home.sessionVariables.T3CODE_HOME = t3Home;

        # Temporary until home-manager's programs.t3code respects T3CODE_HOME / preferXdgDirectories.
        home.activation.t3codeThemes = lib.mkIf (config.programs.t3code.themes != { }) (
          lib.mkForce (
            lib.hm.dag.entryAfter [ "writeBoundary" ] (
              lib.concatStringsSep "\n" (
                lib.mapAttrsToList (
                  id: theme:
                  let
                    src =
                      if builtins.isAttrs theme && !lib.isDerivation theme then
                        "${jsonFormat.generate "t3code-theme-${id}" theme}"
                      else
                        "${theme}";
                    dst = "${t3Home}/userdata/themes/${id}.json";
                  in
                  ''
                    if [ -L ${lib.escapeShellArg dst} ] || ! ${lib.getExe' pkgs.diffutils "cmp"} -s ${lib.escapeShellArg src} ${lib.escapeShellArg dst}; then
                      run ${lib.getExe' pkgs.coreutils "install"} -Dm644 ${lib.escapeShellArg src} ${lib.escapeShellArg dst}
                    fi
                  ''
                ) config.programs.t3code.themes
              )
            )
          )
        );

        home.activation.t3codeModelHides = lib.hm.dag.entryAfter [ "t3codeSettingsActivation" ] (
          let
            jq = lib.getExe pkgs.jq;
            curl = lib.getExe pkgs.curl;
            json5Exe = lib.getExe json5;
            modelHidesJq = pkgs.writeText "t3code-model-hides.jq" (builtins.readFile ./t3code-model-hides.jq);
            instanceNames = lib.concatMapStringsSep " " lib.escapeShellArg (
              builtins.attrNames providerInstances
            );
            driversJson = lib.escapeShellArg (
              builtins.toJSON (lib.mapAttrs (_: v: v.driver) providerInstances)
            );
          in
          ''
            settings="${t3Home}/userdata/settings.json"
            caches_dir="${t3Home}/caches"
            if [ ! -e "$settings" ]; then
              mkdir -p "$(dirname "$settings")"
              echo '{}' > "$settings"
            fi
            cache_files=()
            for h in ${instanceNames}; do
              [ -f "$caches_dir/$h.json" ] && cache_files+=("$caches_dir/$h.json")
            done
            if [ "''${#cache_files[@]}" -gt 0 ]; then
              caches=$(${jq} -n '
                reduce inputs as $in ({};
                  .[input_filename | split("/")[-1] | rtrimstr(".json")] = [($in.models // [])[].slug | strings]
                )
              ' "''${cache_files[@]}" 2>/dev/null) || caches='{}'
            else
              caches='{}'
            fi
            catalog=$(${curl} -fsS -m 5 https://models.dev/api.json 2>/dev/null) || catalog='{}'
            result=$(printf '%s' "$catalog" \
              | ${jq} -c --argjson caches "$caches" --argjson drivers ${driversJson} -f ${modelHidesJq} 2>/dev/null) || result=
            if [ -n "''${result:-}" ]; then
              tmp=$(mktemp "$settings.XXXXXX")
              if ${json5Exe} --as-json "$settings" \
                | ${jq} --argjson result "$result" \
                  'reduce ($result | to_entries[]) as $entry (.;
                    .providerModelPreferences[$entry.key].hiddenModels = (
                      (((.providerModelPreferences[$entry.key].hiddenModels // []) - $entry.value.keeps) + $entry.value.hides)
                      | unique
                    )
                  )' > "$tmp"; then
                mv "$tmp" "$settings"
              else
                rm -f "$tmp"
                exit 1
              fi
            fi
          ''
        );

        # Recover T3 threads and their attachments. A new provider session can
        # consume that history without restoring native session stores or login files.
        home.backup.paths =
          map (path: "${t3HomeRel}/${path}") [
            "workflows"
            "userdata/statev2.sqlite"
            "userdata/statev2.sqlite-wal"
            "userdata/statev2.sqlite-journal"
            "userdata/attachments"
            "userdata/environment-id"
            "userdata/settings.json"
            "userdata/client-settings.json"
            "userdata/keybindings.json"
            "userdata/themes"
          ]
          ++ [
            ".config/opencode/opencode.jsonc"
            ".config/opencode/plugins"
            ".config/codex/config.toml"
          ];
        home.backup.excludes = [
          ".config/opencode/plugins/webfetch-defuddle.ts"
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

        xdg.configFile."opencode/plugins/webfetch-defuddle.ts".text =
          builtins.replaceStrings [ "@defuddle@" ] [ (lib.getExe pkgs.defuddle) ]
            (builtins.readFile ./webfetch-defuddle.ts);

        programs.t3code = {
          enable = true;
          enableMcpIntegration = true;
          package = lib.mkDefault (if pkgs ? t3code-desktop then pkgs.t3code-desktop else pkgs.t3code);

          userSettings.providerInstances = providerInstances;

          server.enable = true;
        };

        systemd.user.services.t3code.Service.EnvironmentFile = [
          (pkgs.writeText "t3code-environment" ''
            CODEX_HOME=${config.xdg.configHome}/codex
            T3CODE_HOME=${t3Home}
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
        export T3CODE_HOME=${lib.escapeShellArg config.home.sessionVariables.T3CODE_HOME}
        export T3CODE_DESKTOP_LAUNCHER_PATH="$0"
        exec ${lib.getExe' config.programs.t3code.package "t3code-desktop"} "$@"
      '';
    in
    {
      home.packages = [ launcher ];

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
