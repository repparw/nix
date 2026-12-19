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
  cloudFixture = signal: {
    url =
      if signal == "metrics" then
        "https://metrics.example.test/api/prom/push"
      else
        "https://logs.example.test/loki/api/v1/push";
    username = "fixture-${signal}";
    tokenFile = "/run/secrets/fixture-${signal}";
  };
  cloudConfig =
    signals:
    (inputs.self.nixosConfigurations.epsilon.extendModules {
      modules = [
        {
          modules.monitoring.agent.cloud = lib.genAttrs [ "metrics" "logs" ] (
            signal: if builtins.elem signal signals then cloudFixture signal else null
          );
        }
      ];
    }).config;
  cloudVariants = map cloudConfig [
    [ "metrics" ]
    [ "logs" ]
    [
      "metrics"
      "logs"
    ]
  ];
  persistencePaths = map (
    entry: if builtins.isAttrs entry then entry.directory else entry
  ) (cfg "epsilon").environment.persistence."/persist".directories;
  cloudOnly =
    host:
    let
      config = cfg host;
    in
    config.services.alloy.enable
    && !config.services.prometheus.enable
    && !config.services.loki.enable
    && !config.services.grafana.enable
    && !(config.sops.secrets ? monitoring-agent-password)
    && !(config.sops.secrets ? monitoring-ingestion-users)
    && !(config.modules.services.definitions ? grafana)
    &&
      lib.all
        (
          signal:
          builtins.elem "grafana-cloud-${signal}-token:/run/secrets/grafana-cloud-write-token" config.systemd.services.alloy.serviceConfig.LoadCredential
        )
        [
          "metrics"
          "logs"
        ];
in
assert lib.all cloudOnly hosts;
assert lib.all (port: !(builtins.elem port (cfg "epsilon").networking.firewall.allowedTCPPorts)) [
  9090
  3100
  3001
  12345
];
assert lib.all (path: !(builtins.elem path persistencePaths)) [
  "/var/lib/grafana"
  "/var/lib/loki"
  "/var/lib/prometheus2"
];
assert lib.all (host: (cfg host).systemd.timers ? fleet-health-metrics) hosts;
assert lib.all (host: (cfg host).environment.etc ? "ssh/authorized_keys.d/root") hosts;
pkgs.runCommand "check-monitoring-fleet"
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
    PYTHONDONTWRITEBYTECODE=1 python3 ${./grafana-cloud-backup.py} ${../scripts/grafana-cloud-backup.py}
    touch $out
  ''
