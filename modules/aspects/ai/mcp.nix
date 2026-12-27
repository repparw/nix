{
  inputs,
  lib,
  ...
}:
{
  den.aspects.ai.provides.mcp = {
    nixos =
      { config, ... }:
      {
        sops.secrets.instaboxEnv = {
          sopsFile = ../../../secrets/instabox.sops.yaml;
          owner = config.users.users.repparw.name;
        };
      };

    homeManager =
      { pkgs, ... }:
      {
        home.packages = [
          pkgs.google-cloud-sdk
          pkgs.gws
        ];

        programs.mcp = {
          enable = true;
          servers.instabox = {
            url = "https://api.instabox.sh/mcp";
            headers = {
              "X-API-Key" = "\${INSTABOX_API_KEY}";
            };
          };
        };
      };
  };

  den.aspects.ai.provides.browse-desktop.homeManager =
    { config, pkgs, ... }:
    let
      profileDir = "${config.xdg.configHome}/net.imput.helium";
      heliumBrowse = pkgs.writeShellScript "helium-browse" ''
        exec ${lib.getExe' config.programs.helium.package "helium"} \
          --user-data-dir=${lib.escapeShellArg profileDir} \
          --silent-debugger-extension-api \
          --password-store=basic \
          "$@"
      '';
      # Skip the script directory so Python doesn't index /nix/store for imports.
      browseMcp = pkgs.writeShellScript "browse-mcp" ''
        exec ${lib.getExe pkgs.python3} -P ${../../scripts/browse-mcp-lazy.py} \
          ${lib.getExe pkgs.opencode-browse} \
          ${heliumBrowse} \
          ${lib.escapeShellArg profileDir} \
          ${lib.getExe' pkgs.systemd "systemd-run"}
      '';
    in
    {
      programs.mcp.servers.browse = {
        command = "${browseMcp}";
        args = [ ];
      };
    };

  perSystem =
    { pkgs, system, ... }:
    let
      stripContext =
        value:
        if builtins.isString value then
          builtins.unsafeDiscardStringContext value
        else if builtins.isList value then
          map stripContext value
        else if builtins.isAttrs value && !lib.isDerivation value then
          lib.mapAttrs (_: stripContext) value
        else
          value;
      # Inspect the JSON Home Manager actually merges, without building a whole home.
      checkSettings =
        host:
        let
          machine = inputs.self.nixosConfigurations.${host};
          user = machine.config.home-manager.users.repparw;
          home =
            (machine.extendModules {
              modules = [
                {
                  home-manager.users.repparw.programs = {
                    t3code.userSettings = lib.mkForce (stripContext user.programs.t3code.userSettings);
                    mcp.servers = lib.mapAttrs (
                      _: server:
                      lib.optionalAttrs (builtins.isString (server.command or null)) {
                        command = lib.mkForce (builtins.unsafeDiscardStringContext server.command);
                      }
                    ) user.programs.mcp.servers;
                  };
                }
              ];
            }).config.home-manager.users.repparw;
          activation = home.home.activation.t3codeSettingsActivation.data;
          match = builtins.match ".*(${builtins.storeDir}/[a-z0-9]+-t3code-user-settings).*" activation;
          settings = lib.addContextFrom activation (builtins.head match);
        in
        assert lib.assertMsg (
          home.programs.t3code.enableMcpIntegration && match != null
        ) "${host} is missing T3 MCP integration or generated settings";
        ''
          echo "Checking T3 MCP settings on ${host}"
          ${lib.getExe pkgs.jq} -e '
            .mcpServers.instabox.transport |
            .type == "http" and .url == "https://api.instabox.sh/mcp" and
            any(.headers[]; .name == "X-API-Key" and .value == "''${INSTABOX_API_KEY}")
          ' ${settings}
        '';
      hosts = {
        x86_64-linux = [ "alpha" ];
        aarch64-linux = [
          "epsilon"
          "pi"
        ];
      };
    in
    {
      packages = lib.optionalAttrs (system == "x86_64-linux") {
        inherit (inputs.self.nixosConfigurations.alpha.pkgs) opencode-browse;
      };
      checks = {
        t3code-mcp = pkgs.runCommandLocal "check-t3code-mcp" { } ''
          ${lib.concatMapStringsSep "\n" checkSettings hosts.${system}}
          touch "$out"
        '';
      }
      // lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
        browse-mcp =
          let
            browse = inputs.self.nixosConfigurations.alpha.pkgs.opencode-browse;
          in
          pkgs.runCommandLocal "check-browse-mcp" { } ''
            BROWSE_BIN=${lib.getExe browse} \
            BROWSE_VERSION=${browse.version} \
              ${lib.getExe pkgs.python3} -m unittest discover -s ${../../scripts} -p test_browse_mcp_lazy.py
            touch "$out"
          '';
      };
    };
}
