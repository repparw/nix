{
  inputs,
  lib,
  ...
}:
let
  lazyNixos =
    pkgs:
    let
      server = pkgs.mcp-nixos;
      python = lib.getExe pkgs.python3;
      # Use the application's scoped dependencies (including its own MCP SDK).
      paths = "${server}/${pkgs.python3.sitePackages}:${pkgs.python3.pkgs.makePythonPath server.propagatedBuildInputs}";
      snapshot = pkgs.runCommand "mcp-nixos-discovery.json" { } ''
        export HOME=$TMPDIR FASTMCP_CHECK_FOR_UPDATES=off PYTHONPATH=${paths}
        timeout 120 ${python} ${./mcp/discover.py} ${lib.getExe server} > "$out"
      '';
    in
    pkgs.writeShellScript "mcp-nixos-stdio" ''
      export MCP_SERVER_PATH=${paths}
      exec ${python} -I ${./mcp/lazy.py} ${lib.getExe server} ${snapshot} "$@"
    '';
in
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
          pkgs.mcp-nixos
          pkgs.google-cloud-sdk
          pkgs.gws
        ];

        programs.mcp = {
          enable = true;
          servers = {
            nixos = {
              command = "${lazyNixos pkgs}";
              args = [ ];
            };

            instabox = {
              url = "https://api.instabox.sh/mcp";
              headers = {
                "X-API-Key" = "\${INSTABOX_API_KEY}";
              };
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
      browseMcp = pkgs.writeShellScript "browse-mcp" ''
        exec ${lib.getExe pkgs.python3} ${../../scripts/browse-mcp-lazy.py} \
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
      # Inspect the JSON Home Manager actually merges, without building a whole home.
      checkSettings =
        host:
        let
          home = inputs.self.nixosConfigurations.${host}.config.home-manager.users.repparw;
          activation = home.home.activation.t3codeSettingsActivation.data;
          match = builtins.match ".*(${builtins.storeDir}/[a-z0-9]+-t3code-user-settings).*" activation;
          settings = lib.addContextFrom activation (builtins.head match);
        in
        assert lib.assertMsg (
          home.programs.t3code.enableMcpIntegration && match != null
        ) "${host} is missing T3 MCP integration or generated settings";
        ''
          echo "Checking T3 MCP settings on ${host}"
          ${lib.getExe pkgs.jq} -e --arg command "${lazyNixos pkgs}" '
            (.mcpServers.nixos.transport |
              .type == "stdio" and .command == $command and .args == []) and
            (.mcpServers.instabox.transport |
              .type == "http" and .url == "https://api.instabox.sh/mcp" and
              any(.headers[]; .name == "X-API-Key" and .value == "''${INSTABOX_API_KEY}"))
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
      checks = {
        t3code-mcp = pkgs.runCommandLocal "check-t3code-mcp" { } ''
          ${lib.concatMapStringsSep "\n" checkSettings hosts.${system}}
          export HOME=$TMPDIR FASTMCP_CHECK_FOR_UPDATES=off
          timeout 180 ${lib.getExe pkgs.python3} ${./mcp/test_stdio.py} \
            ${lib.getExe pkgs.mcp-nixos} ${lazyNixos pkgs}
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
