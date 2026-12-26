{ pkgs }:
let
  mkEventIngest =
    {
      name,
      dir,
      extraCheck ? "",
    }:
    let
      source = pkgs.runCommand "hermes-${name}-ingest-source" { } ''
        mkdir -p "$out"
        cp ${dir}/triage.py "$out/triage.py"
        cp ${./event_ingest.py} "$out/event_ingest.py"
      '';
      entrypoint = "${source}/triage.py";
    in
    {
      ingest = pkgs.writeShellApplication {
        name = "hermes-${name}-ingest";
        runtimeInputs = [ pkgs.python3 ];
        text = ''
          exec python3 ${entrypoint} ingest --home /home/repparw/services/hermes/.hermes
        '';
      };
      check =
        pkgs.runCommandLocal "check-hermes-${name}-triage"
          {
            nativeBuildInputs = [ pkgs.python3 ];
          }
          ''
            cp ${dir}/triage.py triage.py
            cp ${./event_ingest.py} event_ingest.py
            cp ${dir}/test_triage.py test_triage.py
            python3 -m unittest -v test_triage
            ${extraCheck}
            touch $out
          '';
    };

  alertPython = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);
  alertSource = pkgs.writeText "grafana-alert-triage.py" (builtins.readFile ./alert/triage.py);
in
{
  crash = mkEventIngest {
    name = "crash";
    dir = ./crash;
  };

  package = mkEventIngest {
    name = "package";
    dir = ./package;
    extraCheck = ''
      python3 ${../../../scripts/package-update-event.test.py} ${../../../scripts/package-update-event.py}
    '';
  };

  alert = {
    receiver = pkgs.writeShellApplication {
      name = "grafana-alert-triage";
      runtimeInputs = [ alertPython ];
      text = ''
        exec python3 ${alertSource} "$@"
      '';
    };
    check =
      pkgs.runCommandLocal "check-grafana-alert-triage"
        {
          nativeBuildInputs = [ alertPython ];
        }
        ''
          cp ${./alert/triage.py} triage.py
          cp ${./alert/test_triage.py} test_triage.py
          python3 test_triage.py ./triage.py
          touch $out
        '';
  };
}
