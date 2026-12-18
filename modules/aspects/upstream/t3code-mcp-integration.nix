{ den, ... }:
{
  den.aspects.ai.provides.t3code.provides.to-users.homeManager =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.programs.t3code;
      t3Home = "${config.xdg.stateHome}/t3";
      userDataDir = "${t3Home}/userdata";
      themesDir = "${userDataDir}/themes";
      jsonFormat = pkgs.formats.json { };
      json5 = pkgs.python3Packages.toPythonApplication pkgs.python3Packages.json5;

      themeFiles = lib.mapAttrs (
        id: theme:
        if builtins.isAttrs theme && !lib.isDerivation theme then
          jsonFormat.generate "t3code-theme-${id}" theme
        else if lib.isDerivation theme then
          theme
        else
          pkgs.runCommand "t3code-theme-${id}" { } "cp ${lib.escapeShellArg "${theme}"} $out"
      ) cfg.themes;

      toKeyValueList = lib.mapAttrsToList (
        name: value: {
          inherit name value;
          sensitive = false;
        }
      );

      transformMcpServer =
        name: server:
        let
          resolvedEnabled = lib.hm.mcp.resolveEnabled server;
          isHttp = (server.url or null) != null;
          wrapped = lib.hm.mcp.wrapEnvFilesCommand { inherit pkgs name; } server;
        in
        {
          enabled = if resolvedEnabled == null then true else resolvedEnabled;
          transport =
            if isHttp then
              {
                type = "http";
                inherit (server) url;
                headers = toKeyValueList (server.headers or { });
              }
            else
              {
                type = "stdio";
                inherit (wrapped) command;
                args = wrapped.args or [ ];
                env = toKeyValueList (wrapped.env or { });
              };
        };

      transformedMcpServers = lib.optionalAttrs (cfg.enableMcpIntegration && config.programs.mcp.enable) (
        lib.mapAttrs transformMcpServer config.programs.mcp.servers
      );

      mergedUserSettings = lib.recursiveUpdate (lib.optionalAttrs (transformedMcpServers != { }) {
        mcpServers = transformedMcpServers;
      }) cfg.userSettings;

      reservedMcpServerNames = [
        "t3-code"
        "t3-code-direct"
      ];

      validMcpServerName =
        name:
        builtins.match "^[a-z][a-z0-9_-]{0,47}$" name != null && !lib.elem name reservedMcpServerNames;

      invalidMcpServerNames = lib.filter (name: !validMcpServerName name) (
        lib.optionals (builtins.isAttrs (mergedUserSettings.mcpServers or null)) (
          lib.attrNames mergedUserSettings.mcpServers
        )
      );
    in
    {
      options.programs.t3code.enableMcpIntegration = lib.mkOption {
        type = lib.types.bool;
        default = false;
        example = true;
        description = ''
          Whether to integrate the MCP server config from
          {option}`programs.mcp.servers` into
          {option}`programs.t3code.userSettings.mcpServers`.

          Temporary port of nix-community/home-manager#10312 until it
          reaches the pinned home-manager input.
        '';
      };

      config = lib.mkIf cfg.enable {
        assertions = [
          {
            assertion = invalidMcpServerNames == [ ];
            message = ''
              programs.t3code: invalid or reserved MCP server names: ${lib.concatStringsSep ", " invalidMcpServerNames}.
              Server names must be 1 to 48 characters matching ^[a-z][a-z0-9_-]*$ and cannot be "t3-code" or "t3-code-direct".
            '';
          }
        ];

        home.activation.t3codeSettingsActivation =
          lib.mkIf (cfg.mutableUserSettings && mergedUserSettings != { })
            (
              lib.mkForce (
                lib.hm.dag.entryAfter [ "linkGeneration" ] (
                  lib.hm.generators.mkImpureConfigMerger {
                    inherit pkgs;
                    format = "json";
                    empty = "{}";
                    jqOperation = "$dynamic * $static";
                    path = "${userDataDir}/settings.json";
                    mode = "600";
                    staticSettings = jsonFormat.generate "t3code-user-settings" mergedUserSettings;
                    reader = "${lib.getExe json5} --as-json";
                  }
                )
              )
            );

        home.activation.t3codeThemes = lib.mkIf (cfg.themes != { }) (
          lib.mkForce (
            lib.hm.dag.entryAfter [ "writeBoundary" ] ''
              if [[ ! -v DRY_RUN ]]; then
                ${lib.getExe' pkgs.coreutils "mkdir"} -p ${lib.escapeShellArg themesDir}
              fi
              ${lib.concatStringsSep "\n" (
                lib.mapAttrsToList (
                  id: source:
                  let
                    target = "${themesDir}/${id}.json";
                  in
                  ''
                    if [ -L ${lib.escapeShellArg target} ] || ! ${lib.getExe' pkgs.diffutils "cmp"} -s ${lib.escapeShellArg (toString source)} ${lib.escapeShellArg target}; then
                      if [[ -v DRY_RUN ]]; then
                        echo ${lib.escapeShellArg "Would install T3 Code theme ${target}"}
                      else
                        tmp=$(${lib.getExe' pkgs.coreutils "mktemp"} ${lib.escapeShellArg "${themesDir}/.${id}.XXXXXXXX"})
                        ${lib.getExe' pkgs.coreutils "install"} -m 0644 ${lib.escapeShellArg (toString source)} "$tmp"
                        ${lib.getExe' pkgs.coreutils "mv"} -fT "$tmp" ${lib.escapeShellArg target}
                      fi
                    fi
                  ''
                ) themeFiles
              )}
            ''
          )
        );

        home.file = lib.mkIf (!cfg.mutableUserSettings && mergedUserSettings != { }) {
          "${lib.removePrefix "${config.home.homeDirectory}/" userDataDir}/settings.json".source =
            lib.mkForce (jsonFormat.generate "t3code-user-settings" mergedUserSettings);
        };
      };
    };
}
