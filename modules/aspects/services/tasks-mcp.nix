{ ... }:
let
  port = 18131;
  package = pkgs: pkgs.callPackage ../../_packages/caldav-mcp.nix { };
in
{
  den.aspects.nixos-services.provides.tasks-mcp = {
    service-registry = {
      name = "mcp";
      definition = {
        hostname = "mcp";
        inherit port;
        auth = "one_factor";
      };
    };
    nixos = { pkgs, lib, ... }: {
      systemd.services.tasks-mcp = {
        description = "Owner-only Tasks MCP";
        wantedBy = [ "multi-user.target" ];
        # The Access output alone selects the fixture. Personal mode also requires
        # runtime credentials and never registers writes.
        unitConfig.ConditionPathExists = "/run/tasks-mcp-access.json";
        serviceConfig = {
          LoadCredential = "access.json:/run/tasks-mcp-access.json";
          ExecStart = "${lib.getExe (package pkgs)} ${toString port}";
          DynamicUser = true;
          KillMode = "mixed";
          PrivateTmp = true;
          ProtectHome = true;
          ProtectSystem = "strict";
          NoNewPrivileges = true;
          Restart = "on-failure";
          RestartSec = "5s";
          UMask = "0077";
        };
        environment.DENO_DIR = "/tmp/deno";
      };
    };
  };
  perSystem =
    { pkgs, ... }:
    let
      pilot = package pkgs;
    in
    {
      packages.tasks-mcp = pilot;
      checks.tasks-mcp =
        pkgs.runCommand "check-tasks-mcp"
          {
            nativeBuildInputs = [
              pkgs.deno
              pkgs.radicale
            ];
          }
          ''
            export HOME=$TMPDIR DENO_NO_UPDATE_CHECK=1 RADICALE_BIN=${pkgs.radicale}/bin/radicale
            cp -r ${pilot}/lib source
            chmod -R u+w source
            cd source
            cp -r ${./tasks-mcp/test} test
            deno test --vendor --no-npm --frozen --cached-only -A test/stack_test.ts
            touch "$out"
          '';
    };
}
