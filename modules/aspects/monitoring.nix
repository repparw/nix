{ den, ... }:
{
  den.aspects.monitoring.includes = [ den.aspects.monitoring._.health ];

  den.aspects.monitoring.nixos =
    { config, lib, ... }:
    let
      excludedMounts = [
        "/dev"
        "/proc"
        "/sys"
        "/run/credentials"
        "/var/lib/docker"
        "/var/lib/containers/storage"
      ]
      ++ config.modules.monitoring.agent.extraExcludedMounts;
      excludedMountsRegex =
        "^(" + lib.concatStringsSep "|" (map lib.escapeRegex excludedMounts) + ")($|/)";
    in
    {
      options.modules.monitoring.cloudUrl = lib.mkOption {
        type = lib.types.str;
        default = "https://repparw.grafana.net";
        description = "Grafana Cloud stack origin for the dashboard and independent reachability checks.";
      };
      options.modules.monitoring.agent.extraExcludedMounts = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Additional literal filesystem mountpoints omitted from Alloy collection.";
      };

      config = {
        assertions = [
          {
            assertion =
              builtins.match "https://[A-Za-z0-9-]+[.]grafana[.]net/?" config.modules.monitoring.cloudUrl != null;
            message = "modules.monitoring.cloudUrl must be a Grafana Cloud HTTPS origin";
          }
        ];

        sops.secrets.grafana-cloud-write-token = {
          sopsFile = ../../secrets + "/${config.networking.hostName}/grafana-cloud.sops.yaml";
          key = "token";
          restartUnits = [ "alloy.service" ];
        };

        services.alloy = {
          enable = true;
          extraFlags = [
            "--disable-reporting"
            "--stability.level=experimental"
          ];
        };

        environment.etc."alloy/config.alloy".text = ''
          prometheus.exporter.unix "node" {
            enable_collectors = ["systemd"]

            systemd {
              enable_restarts = true
              start_time     = true
            }

            textfile {
              directory = "/var/lib/fleet-metrics/textfile"
            }

            filesystem {
              mount_points_exclude = "${excludedMountsRegex}"
            }
          }

          prometheus.scrape "node_cloud" {
            targets         = prometheus.exporter.unix.node.targets
            forward_to      = [prometheus.relabel.node_budget.receiver]
            job_name        = "node"
            scrape_interval = "60s"
          }

          prometheus.relabel "node_budget" {
            forward_to = [prometheus.remote_write.cloud.receiver]
            rule {
              source_labels = ["__name__", "state"]
              regex = "node_systemd_unit_state;(inactive|activating|deactivating)"
              action = "drop"
            }
          }

          prometheus.scrape "alloy_cloud" {
            targets         = [{ "__address__" = "127.0.0.1:12345", "host" = "${config.networking.hostName}" }]
            honor_labels    = false
            forward_to      = [prometheus.relabel.alloy.receiver]
            job_name        = "alloy"
            scrape_interval = "60s"
          }

          prometheus.relabel "alloy" {
            forward_to = [prometheus.remote_write.cloud.receiver]
            rule {
              source_labels = ["__name__"]
              regex = ".*_bucket"
              action = "drop"
            }
          }

          prometheus.remote_write "cloud" {
            external_labels = { host = "${config.networking.hostName}" }

            endpoint {
              url = "https://prometheus-prod-40-prod-sa-east-1.grafana.net/api/prom/push"
              basic_auth {
                username = "3689389"
                password_file = "/run/credentials/alloy.service/grafana-cloud-write-token"
              }
            }
          }

          loki.relabel "journal" {
            forward_to = []

            rule {
              source_labels = ["__journal__systemd_unit"]
              regex         = "^(init\\.scope|session-[0-9]+\\.scope|bluetooth\\.service)$"
              action        = "drop"
            }
            rule {
              source_labels = ["__journal__systemd_unit"]
              target_label  = "unit"
            }
            rule {
              source_labels = ["__journal_priority_keyword"]
              target_label  = "level"
            }
            rule {
              source_labels = ["__journal_syslog_identifier"]
              target_label  = "identifier"
            }
          }

          loki.source.journal "host" {
            forward_to    = [loki.secretfilter.journal.receiver]
            relabel_rules = loki.relabel.journal.rules
            labels        = { host = "${config.networking.hostName}", source = "journald" }
            max_age       = "12h"
          }

          loki.secretfilter "journal" {
            forward_to    = [loki.write.cloud.receiver]
            redact_percent = 100
          }

          loki.write "cloud" {
            wal {
              enabled = true
            }
            endpoint {
              // A bounded retry budget, not an open-ended loop. Zero means
              // retry forever, which on 2026-11-10 to 2026-11-12 re-sent
              // one stuck WAL batch to Grafana Cloud about 2,400 times:
              // 67.6 GB and 913.7 M entries, more than the free tier's
              // 50 GB allowance. Ten retries span roughly nine minutes of
              // backoff; after that the batch is dropped and counted in
              // loki_write_dropped_entries_total.
              max_backoff_retries = 10
              url = "https://logs-prod-024.grafana.net/loki/api/v1/push"
              basic_auth {
                username = "1840359"
                password_file = "/run/credentials/alloy.service/grafana-cloud-write-token"
              }
            }
          }

        '';

        systemd.services.alloy.serviceConfig.LoadCredential = [
          "grafana-cloud-write-token:${config.sops.secrets.grafana-cloud-write-token.path}"
        ];

        systemd.tmpfiles.rules = [
          "d /var/lib/fleet-metrics/textfile 0755 root root - -"
        ];

        modules.persistence.directories = [
          {
            directory = "/var/lib/fleet-health-metrics";
            mode = "0700";
          }
          {
            directory = "/var/lib/private/alloy";
            mode = "0755";
          }
        ];
      };
    };

  den.aspects.monitoring.provides.dashboard.nixos =
    { config, lib, ... }:
    let
      fqdn = "grafana.${config.modules.services.domain}";
      legacyFqdn = "metrics.${config.modules.services.domain}";
      origin = lib.removeSuffix "/" config.modules.monitoring.cloudUrl;
    in
    {
      services.traefik.dynamicConfigOptions.http = {
        routers.grafana = {
          rule = "Host(`${fqdn}`) || Host(`${legacyFqdn}`)";
          service = "noop@internal";
          middlewares = [ "grafana-cloud-redirect" ];
        };
        middlewares.grafana-cloud-redirect.redirectRegex = {
          regex = "^https?://(?:${lib.escapeRegex fqdn}|${lib.escapeRegex legacyFqdn})([/?].*|$)";
          replacement = origin + "\${1}";
          permanent = false;
        };
      };

    };
}
