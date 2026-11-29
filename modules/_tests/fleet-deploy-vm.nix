# nix build --impure --expr 'import ./modules/_tests/fleet-deploy-vm.nix' --no-link -L
let
  flake = builtins.getFlake (toString ../..);
  pkgs = import flake.inputs.nixpkgs { system = "x86_64-linux"; };
  inherit (pkgs) lib;
  pi = flake.nixosConfigurations.pi;
  unitState =
    (import ../aspects/fleet-unit-state.nix { den = null; }).den.aspects.fleet-unit-state.nixos;
  launcher = pi.config.systemd.services.fleet-deploy;
  payload = pkgs.writeShellScript "deploy-fixture" ''
    echo started >> /run/deploy-invocations
    if [[ -e /run/deploy-fail ]]; then exit 1; fi
    until [[ -e /run/deploy-complete ]]; do ${lib.getExe' pkgs.coreutils "sleep"} 0.1; done
  '';
  settings = pkgs.writeText "fleet-health-fixture.json" (
    builtins.toJSON {
      deploymentController = true;
      requiredUnits = [ ];
      exports = [ ];
      probes = [ ];
    }
  );
in
pkgs.testers.runNixOSTest {
  name = "fleet-deploy-failure";
  nodes.machine =
    { config, ... }:
    {
      imports = [ unitState ];
      system.stateVersion = "26.05";
      networking.useDHCP = false;
      systemd.tmpfiles.rules = [
        "d /var/lib/auto-update 0700 root root -"
        "d /var/lib/fleet-metrics/textfile 0755 root root -"
      ];
      systemd.services.fleet-deploy = {
        inherit (launcher) description;
        serviceConfig.Type = launcher.serviceConfig.Type;
        script =
          builtins.replaceStrings
            [
              (toString pi.pkgs.systemd)
              (lib.getExe pi.config.modules.fleet-unit-state.record)
              (lib.getExe pi.config.modules.fleet-update.package)
            ]
            [
              (toString pkgs.systemd)
              (lib.getExe config.modules.fleet-unit-state.record)
              (toString payload)
            ]
            (builtins.unsafeDiscardStringContext launcher.script);
      };
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "fleet-reboot-required" "exit 1")
        (pkgs.writeShellScriptBin "collect-fleet-health" ''
          export STATE_DIRECTORY=/run
          exec ${lib.getExe pkgs.python3} ${../scripts/fleet-health-metrics.py} ${settings}
        '')
      ];
    };
  testScript = ''
    machine.wait_for_unit("multi-user.target")
    unit = "fleet-deploy-run.service"
    status = "/var/lib/auto-update/last-attempt-status"
    record = f"/var/lib/fleet-unit-state/{unit}"
    metrics = "/var/lib/fleet-metrics/textfile/fleet-host.prom"
    label = f'fleet_failed_unit{{name="{unit}"}} 1'
    machine.succeed(f"echo 0 > {status}; touch -d @1234 {status}")

    with subtest("refused submission leaves the runner record absent"):
        machine.succeed("printf '[Service]\nExecStart=/bin/sh -c true\n' > "
                        f"/run/systemd/system/{unit}; systemctl daemon-reload")
        machine.fail("systemctl start fleet-deploy.service")
        machine.succeed(f"test ! -e {record} && test ! -e /run/deploy-invocations")
        machine.succeed(f"rm /run/systemd/system/{unit}; systemctl daemon-reload; "
                        "systemctl reset-failed fleet-deploy.service")

    with subtest("early failure survives collection and reaches the metrics file"):
        started = int(machine.succeed("date +%s"))
        machine.succeed("touch /run/deploy-fail; systemctl start fleet-deploy.service")
        machine.wait_until_succeeds(f"test -s {record}")
        machine.wait_until_succeeds(f"! systemctl list-units --all --plain --no-legend '{unit}' | grep -F '{unit}'")
        timestamp, result = machine.succeed(f"cat {record}").split()
        assert result == "exit-code", result
        failure_time = int(machine.succeed(f"date -d '{timestamp}' +%s"))
        assert started <= failure_time <= int(machine.succeed("date +%s")), timestamp
        machine.succeed("collect-fleet-health")
        output = machine.succeed(f"cat {metrics}")
        assert label in output.splitlines(), output
        assert "fleet_deployment_last_attempt_status 0" in output.splitlines(), output
        assert "fleet_deployment_last_attempt_timestamp_seconds 1234" in output.splitlines(), output

    with subtest("duplicate leaves the active runner and its retained failure alone"):
        machine.succeed("rm /run/deploy-fail; systemctl start fleet-deploy.service")
        machine.wait_until_succeeds("grep -c '^started$' /run/deploy-invocations | grep -qx 2")
        machine.succeed("systemctl start fleet-deploy.service")
        machine.succeed("grep -c '^started$' /run/deploy-invocations | grep -qx 2")
        assert machine.succeed(f"cat {record}").split() == [timestamp, result]

    with subtest("success clears the record and the collector series"):
        machine.succeed("touch /run/deploy-complete")
        machine.wait_until_succeeds(f"test ! -e {record}")
        machine.succeed("collect-fleet-health")
        output = machine.succeed(f"cat {metrics}")
        assert label not in output.splitlines(), output
        assert "fleet_deployment_last_attempt_timestamp_seconds 1234" in output.splitlines(), output
  '';
}
