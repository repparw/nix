{
  den,
  lib,
  pkgs,
  ...
}:
{
  den.aspects.ai.provides.t3code = {
    # The Stylix theme is a style concern, but it follows this application.
    includes = [
      (den.lib.policy.when (
        { user, ... }: user.hasAspect den.aspects.style
      ) den.aspects.style.provides.t3code-theme)
    ];

    provides.to-hosts.nixos = {
      programs.nix-ld.enable = true;
    };

    homeManager =
      {
        lib,
        pkgs,
        config,
        ...
      }:
      let
        json5 = pkgs.python3Packages.toPythonApplication pkgs.python3Packages.json5;

        # T3 Code gives each Antigravity instance a private profile directory
        # and deliberately does not link ~/.gemini/config/mcp_config.json into
        # it (pingdotgg/t3code discussion #13117), so install the shared fleet
        # MCP servers into the active profile before launching `agy acp`. The
        # file must be a regular file: the text-generation gate rejects
        # symlinks, and any configured server disables Antigravity-backed
        # background text generation such as thread titles and commit messages
        # (pingdotgg/t3code issue #42608) — those helpers need another system
        # model once this config is present.
        fleetMcpServers = lib.filterAttrs (_: server: server.command != null) config.programs.mcp.servers;

        antigravityMcpConfig =
          if fleetMcpServers == { } then
            null
          else
            (pkgs.formats.json { }).generate "antigravity-profile-mcp-config.json" {
              mcpServers = lib.mapAttrs (_: server: {
                command = server.command;
                args = server.args;
                env = server.env;
              }) fleetMcpServers;
            };

        antigravityCli =
          if antigravityMcpConfig == null then
            lib.getExe pkgs.antigravity-cli
          else
            lib.getExe (
              pkgs.writeShellApplication {
                name = "agy";
                runtimeInputs = [ pkgs.coreutils ];
                text = ''
                  if [ "''${1:-}" = "acp" ]; then
                    profile="''${GEMINI_HOME:-}"
                    prev=""
                    for arg in "''${@:2}"; do
                      if [ "$prev" = "--gemini-dir" ]; then
                        profile="$arg"
                        break
                      fi
                      case "$arg" in
                        --gemini-dir=*)
                          profile="''${arg#--gemini-dir=}"
                          break
                          ;;
                      esac
                      prev="$arg"
                    done

                    if [ -n "$profile" ]; then
                      mkdir -p "$profile/config"
                      install -m 600 ${antigravityMcpConfig} "$profile/config/mcp_config.json"
                    fi
                  fi

                  exec ${lib.getExe pkgs.antigravity-cli} "$@"
                '';
              }
            );

        antigravity = {
          driver = "antigravity";
          enabled = true;
          config = {
            enabled = true;
            binaryPath = antigravityCli;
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
            settings="${config.home.homeDirectory}/.t3/userdata/settings.json"
            caches_dir="${config.home.homeDirectory}/.t3/caches"
            if [ ! -e "$settings" ]; then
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
            result=$(({ ${curl} -fsS -m 60 https://models.dev/api.json 2>/dev/null || echo '{}'; }) \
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

        programs.t3code = {
          enable = true;
          package = lib.mkDefault (if pkgs ? t3code-desktop then pkgs.t3code-desktop else pkgs.t3code);

          userSettings.providerInstances = providerInstances;

          server = {
            enable = true;
            # The headless unit launches `opencode serve` children, and
            # home.sessionVariables only reach login sessions. Without this
            # file, OPENCODE_CONFIG reached the unit only when an interactive
            # session leaked it into the systemd user manager, so opencode
            # started without the declarative MCP layer after a reboot.
            environmentFile = pkgs.writeText "t3code-environment" (
              lib.concatStringsSep "\n" (
                [
                  "CODEX_HOME=${config.xdg.configHome}/codex"
                ]
                ++ lib.optional (
                  config.programs.opencode.enable && config.programs.opencode.mutableSettings
                ) "OPENCODE_CONFIG=${config.xdg.configHome}/opencode/home-manager.json"
                ++ lib.optional (
                  config.programs.opencode.tui != { }
                ) "OPENCODE_TUI_CONFIG=${config.xdg.configHome}/opencode/home-manager-tui.json"
              )
              + "\n"
            );
          };
        };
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
        exec ${lib.getExe' config.programs.t3code.package "t3code-desktop"} "$@"
      '';
    in
    {
      home.packages = [ launcher ];

      # Browsers resolve URL schemes through GIO, which only consults
      # `mimeinfo.cache` associations when `mimeapps.list` names a default.
      # The app's own `xdg-mime default` call is skipped while Electron runs
      # unpackaged, so declare the handler instead of relying on runtime
      # registration.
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
