{
  inputs,
  lib,
  pkgs,
}:
let
  hosts = [
    "alpha"
    "pi"
    "epsilon"
  ];
  cfg = host: inputs.self.nixosConfigurations.${host}.config;
  alloyConfig = host: (cfg host).environment.etc."alloy/config.alloy".text;
  services = (cfg "epsilon").modules.services;
  privateChecks = lib.filterAttrs (
    _: s: s.monitor && s.healthcheck != null && s.auth != "bypass"
  ) services.definitions;
  privateProbesMatch = lib.all (
    s:
    let
      hostname = "${s.hostname}.${services.domain}";
      address = "https://${services.bridgePrefix}.1${s.healthcheck}";
    in
    lib.hasInfix ''address = "${address}"'' (alloyConfig services.publicEdgeHost)
    && lib.hasInfix ''__param_hostname = "${hostname}"'' (alloyConfig services.publicEdgeHost)
    && lib.all (
      host: !lib.hasInfix ''address = "https://${hostname}${s.healthcheck}"'' (alloyConfig host)
    ) hosts
  ) (lib.attrValues privateChecks);
in
assert
  privateProbesMatch
  || throw "Alloy must probe protected health checks on the private HTTPS listener";
pkgs.runCommandLocal "check-monitoring-fleet"
  {
    nativeBuildInputs = [
      pkgs.grafana-alloy
      pkgs.python3
    ];
  }
  ''
    ${lib.concatMapStringsSep "\n" (
      host:
      "alloy validate --stability.level=experimental ${pkgs.writeText "alloy-${host}.alloy" (alloyConfig host)}"
    ) hosts}
    PYTHONDONTWRITEBYTECODE=1 python3 ${./fleet-health-metrics.py} ${../scripts/fleet-health-metrics.py}
    PYTHONDONTWRITEBYTECODE=1 python3 ${../scripts/fleet-reboot-required.test.py} ${../scripts/fleet-reboot-required.sh}
    touch $out
  ''
