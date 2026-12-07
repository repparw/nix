{
  pkgs,
  crashKnownWaits ? { },
  packageKnownWaits ? { },
}:
let
  mkEventTriage =
    {
      name,
      dir,
      knownWaits,
      extraCheck ? "",
    }:
    let
      source = pkgs.runCommand "hermes-${name}-triage-source" { } ''
        mkdir -p "$out"
        cp ${dir}/triage.py "$out/triage.py"
        cp ${./event_ingest.py} "$out/event_ingest.py"
      '';
      entrypoint = "${source}/triage.py";
      knownWaitsFile = pkgs.writeText "hermes-${name}-known-waits.json" (builtins.toJSON knownWaits);
    in
    {
      ingest = pkgs.writeShellApplication {
        name = "hermes-${name}-ingest";
        runtimeInputs = [ pkgs.python3 ];
        text = ''
          exec python3 ${entrypoint} ingest --home /home/repparw/services/hermes/.hermes
        '';
      };
      gate = pkgs.writeText "${name}_triage_cron.py" ''
        import runpy
        import sys
        sys.path.insert(0, ${builtins.toJSON (toString source)})
        sys.argv = [${builtins.toJSON entrypoint}, "gate", "--known-waits", ${builtins.toJSON (toString knownWaitsFile)}]
        runpy.run_path(${builtins.toJSON entrypoint}, run_name="__main__")
      '';
      enroll = pkgs.writeText "${name}_triage_enroll.py" (builtins.readFile "${dir}/enroll.py");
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

  alertSource = pkgs.writeText "grafana-alert-triage.py" (builtins.readFile ./alert/triage.py);
in
{
  crash = mkEventTriage {
    name = "crash";
    dir = ./crash;
    knownWaits = crashKnownWaits;
  };

  package = mkEventTriage {
    name = "package";
    dir = ./package;
    knownWaits = packageKnownWaits;
    extraCheck = ''
      python3 ${../../../scripts/package-update-event.test.py} ${../../../scripts/package-update-event.py}
    '';
  };

  alert = {
    receiver = pkgs.writeShellApplication {
      name = "grafana-alert-triage";
      runtimeInputs = [ pkgs.python3 ];
      text = ''
        exec python3 ${alertSource} "$@"
      '';
    };
    gate = pkgs.writeText "alert_triage_cron.py" ''
      import runpy
      import sys
      sys.argv = [${builtins.toJSON (toString alertSource)}, "gate", "--state", "/var/lib/hermes/.hermes/alert-triage"]
      runpy.run_path(${builtins.toJSON (toString alertSource)}, run_name="__main__")
    '';
    enroll = pkgs.writeText "alert_triage_enroll.py" (builtins.readFile ./alert/enroll.py);
    check =
      pkgs.runCommand "check-grafana-alert-triage"
        {
          nativeBuildInputs = [ pkgs.python3 ];
        }
        ''
          cp ${./alert/triage.py} triage.py
          cp ${./alert/test_triage.py} test_triage.py
          python3 test_triage.py ./triage.py
          touch $out
        '';
  };
}
