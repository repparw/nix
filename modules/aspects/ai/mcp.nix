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
