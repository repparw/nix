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
    nixos =
      {
        config,
        pkgs,
        lib,
        ...
      }:
      {
        sops.secrets.tasksMcpAccess = {
          sopsFile = ../../../secrets/epsilon/tasks-mcp.sops.yaml;
          mode = "0400";
          restartUnits = [ "tasks-mcp.service" ];
        };
        systemd.services.tasks-mcp = {
          description = "Owner-only Tasks MCP";
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            LoadCredential = "access.json:${config.sops.secrets.tasksMcpAccess.path}";
            ExecStart = "${lib.getExe (package pkgs)} ${toString port} --allow-writes";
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
              pkgs.curl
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
            # Importing the handler skips the wrapper, credential loading and shutdown.
            runtime=$(mktemp -d /tmp/tasks-service.XXXXXXXX)
            cleanup() {
              if [ -n "$child" ]; then
                kill "$child" 2>/dev/null || true
                wait "$child" || true
              fi
              rm -rf "$runtime"
            }
            child=
            trap cleanup EXIT
            echo '{"issuer":"https://fixture.cloudflareaccess.com","audience":"fixture","owner":"owner@example.invalid"}' > "$runtime/access.json"
            : > "$runtime/startup"
            CREDENTIALS_DIRECTORY="$runtime" TMPDIR="$runtime" \
              ${pilot}/bin/tasks-mcp 0 2>"$runtime/startup" &
            child=$!
            for attempt in {1..100}; do
              port=$(sed -nE 's|^Listening on http://127[.]0[.]0[.]1:([0-9]+).*|\1|p' "$runtime/startup")
              if [ -n "$port" ]; then break; fi
              kill -0 "$child" || { cat "$runtime/startup"; exit 1; }
              sleep 0.1
            done
            test -n "$port"
            code=$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' --max-time 5 \
              -X POST "http://127.0.0.1:$port/tasks/mcp")
            test "$code" = 401
            kill -TERM "$child"
            wait "$child"
            child=
            test -z "$(find "$runtime" -name 'tasks-mcp-*' -print -quit)"
            touch "$out"
          '';
    };
}
