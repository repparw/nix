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
        pkgs.runCommand "check-hermes-${name}-triage"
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

  alertSource = pkgs.runCommand "grafana-alert-triage-source" { } ''
    mkdir -p "$out"
    cp ${./alert/triage.py} "$out/triage.py"
    cp ${./event_ingest.py} "$out/event_ingest.py"
  '';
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
      runtimeInputs = [ pkgs.python3 ];
      text = ''
        exec python3 ${alertSource}/triage.py "$@"
      '';
    };
    check =
      pkgs.runCommand "check-grafana-alert-triage"
        {
          nativeBuildInputs = [ pkgs.python3 ];
        }
        ''
          cp ${./alert/triage.py} triage.py
          cp ${./event_ingest.py} event_ingest.py
          cp ${./alert/test_triage.py} test_triage.py
          python3 test_triage.py ./triage.py
          touch $out
        '';
  };
}
