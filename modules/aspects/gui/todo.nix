{
  ...
}:
{
  den.aspects.gui.provides.todo = {
    homeManager =
      {
        lib,
        osConfig,
        pkgs,
        ...
      }:
      let
        caldavList = "https://leo.it.tab.digital/remote.php/dav/calendars/ubritos%40gmail.com/personal";
        caldavUser = "ubritos@gmail.com";
        # Reuse the Nextcloud app password provisioned by ../cli/rclone.nix.
        passwordFile = osConfig.sops.secrets.rcloneNextcloud.path;

        t = pkgs.writeShellApplication {
          name = "t";
          runtimeInputs = with pkgs; [
            coreutils
            curl
            python3
          ];
          text = ''
            exec python3 ${../../scripts/todo.py} \
              --caldav-url ${lib.escapeShellArg caldavList} \
              --username ${lib.escapeShellArg caldavUser} \
              --password-file ${lib.escapeShellArg passwordFile} \
              -- "$@"
          '';
        };

        todoExtension = pkgs.runCommandLocal "todo" { } ''
          mkdir -p "$out"
          cp ${./todo-extension/package.json} "$out/package.json"
          substitute ${./todo-extension/add.js} "$out/add.js" \
            --replace-fail '@todoExe@' ${lib.escapeShellArg (lib.getExe t)}
        '';
      in
      {
        home.packages = [ t ];

        programs.vicinae.extensions = [ todoExtension ];
      };
  };

  perSystem =
    { pkgs, ... }:
    {
      checks.todo =
        pkgs.runCommand "check-todo"
          {
            nativeBuildInputs = [
              pkgs.coreutils
              pkgs.curl
              pkgs.python3
            ];
          }
          ''
            PYTHONDONTWRITEBYTECODE=1 python3 ${../../scripts/todo.test.py} ${../../scripts/todo.py}
            touch "$out"
          '';
    };
}
