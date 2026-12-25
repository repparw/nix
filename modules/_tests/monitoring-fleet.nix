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
  cloudFixture = signal: {
    url =
      if signal == "metrics" then
        "https://metrics.example.test/api/prom/push"
      else
        "https://logs.example.test/loki/api/v1/push";
    username = "fixture-${signal}";
    tokenFile = "/run/secrets/fixture-${signal}";
  };
  signals = [
    "metrics"
    "logs"
  ];
  activeSignals = lib.filter (
    signal: (cfg "epsilon").modules.monitoring.agent.cloud.${signal} != null
  ) signals;
  cloudConfig =
    enabled:
    (inputs.self.nixosConfigurations.epsilon.extendModules {
      modules = [
        {
          modules.monitoring.agent.cloud = lib.genAttrs signals (
            signal: if builtins.elem signal enabled then cloudFixture signal else null
          );
        }
      ];
    }).config;
  # The real Epsilon config already goes through alloy validate below.
  cloudVariants = map cloudConfig (
    lib.remove activeSignals [
      [ "metrics" ]
      [ "logs" ]
      signals
    ]
  );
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
    ${lib.concatImapStringsSep "\n" (
      index: variant:
      "alloy validate --stability.level=experimental ${
        pkgs.writeText "alloy-cloud-${toString index}.alloy"
          variant.environment.etc."alloy/config.alloy".text
      }"
    ) cloudVariants}
    PYTHONDONTWRITEBYTECODE=1 python3 ${./fleet-health-metrics.py} ${../scripts/fleet-health-metrics.py}
    PYTHONDONTWRITEBYTECODE=1 python3 ${../scripts/fleet-reboot-required.test.py} ${../scripts/fleet-reboot-required.sh}
    touch $out
  ''
