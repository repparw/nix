{
  inputs,
  lib,
  ...
}:
let
  # Probe only the pinned module's option declarations in unmodified
  # Home Manager. A full homeManagerConfiguration would instantiate an
  # extra x86_64-linux package set and configuration on every evaluation.
  # The fallback declares the same option.
  t3codePath = "${inputs.home-manager}/modules/programs/t3code.nix";
  upstreamOptions =
    if builtins.pathExists t3codePath then
      (import t3codePath {
        config = { };
        pkgs = { };
        inherit lib;
      }).options
    else
      { };
  hasMcpIntegration = (upstreamOptions.programs.t3code or { }) ? enableMcpIntegration;
  backport =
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
                    # A recursive merge would retain the retired server on existing installs.
                    jqOperation = ''
                      ($dynamic | if ((.mcpServers.nixos.transport.command // "")
                        | test("^${builtins.storeDir}/[a-z0-9]+-mcp-nixos-[^/]+/bin/mcp-nixos$"))
                        then del(.mcpServers.nixos) else . end) * $static
                    '';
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
in
{
  den.aspects.ai.provides.t3code.provides.to-users.homeManager.imports = lib.optional (
    !hasMcpIntegration
  ) backport;
}
