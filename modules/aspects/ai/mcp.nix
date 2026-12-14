{
  den,
  inputs,
  lib,
  ...
}:
{
  den.aspects.ai.provides.mcp = {
    provides.to-hosts.nixos =
      { config, ... }:
      {
        # Env-format secret (`INSTABOX_API_KEY=...`) read by the T3 Code
        # server service (see t3code.nix), never placed in the Nix store.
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
              command = lib.getExe pkgs.mcp-nixos;
              args = [ ];
            };

            # T3 Code expands `${VAR}` references in MCP url/headers/env
            # from its server process environment and leaves a server out
            # when the variable is unset. The key itself stays in the
            # sops env file wired into that service in t3code.nix.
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
          ${lib.escapeShellArg profileDir}
      '';
    in
    {
      programs.mcp.servers.browse = {
        command = "${browseMcp}";
        args = [ ];
      };
    };

  perSystem =
    { pkgs, ... }:
    {
      checks = lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
        browse-mcp =
          let
            browse = inputs.self.nixosConfigurations.alpha.pkgs.opencode-browse;
          in
          pkgs.runCommand "check-browse-mcp" { } ''
            BROWSE_BIN=${lib.getExe browse} \
            BROWSE_VERSION=${browse.version} \
              ${lib.getExe pkgs.python3} -m unittest discover -s ${../../scripts} -p test_browse_mcp_lazy.py
            touch "$out"
          '';
      };
    };
}
