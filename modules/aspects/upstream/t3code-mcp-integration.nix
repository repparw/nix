{ den, ... }:
{
  # Temporary Home Manager module for `programs.t3code.enableMcpIntegration`
  # from nix-community/home-manager#10312. Delete this file when that PR
  # reaches the pinned home-manager input; the permanent setting in
  # modules/aspects/ai/t3code.nix then uses the upstream option directly.
  den.aspects.ai.provides.t3code.provides.to-users.homeManager =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.programs.t3code;
      jsonFormat = pkgs.formats.json { };
      json5 = pkgs.python3Packages.toPythonApplication pkgs.python3Packages.json5;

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
                    path = "${config.home.homeDirectory}/.t3/userdata/settings.json";
                    mode = "600";
                    staticSettings = jsonFormat.generate "t3code-user-settings" mergedUserSettings;
                    reader = "${lib.getExe json5} --as-json";
                  }
                )
              )
            );

        home.file = lib.mkIf (!cfg.mutableUserSettings && mergedUserSettings != { }) {
          ".t3/userdata/settings.json".source = lib.mkForce (
            jsonFormat.generate "t3code-user-settings" mergedUserSettings
          );
        };
      };
    };
}
