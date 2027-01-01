{ ... }:
{
  den.aspects.monitoring.provides.health.nixos =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.modules.monitoring.health;
      servicesLib = import ../_services/lib.nix { inherit lib pkgs; };
      services = config.modules.services;
      sites = servicesLib.monitorSites services config;
      probeFor =
        site:
        let
          service = services.definitions.${site.title};
          private = service.healthcheck != null && service.auth != "bypass";
          host = if private then services.publicEdgeHost else services.lanEdgeHost;
        in
        lib.optional (services.hostName == host) (
          {
            name = site.title;
            service = site.title;
            module = if site ? alt-status-codes then "backend" else "healthy";
            address =
              if private then "https://${services.bridgePrefix}.1${service.healthcheck}" else site.check-url;
          }
          // lib.optionalAttrs private {
            # Blackbox uses hostname for both TLS SNI and the HTTP Host header.
            __param_hostname = "${service.hostname}.${services.domain}";
            instance = site.check-url;
          }
        );
      probes =
        lib.concatMap probeFor sites
        ++ lib.optionals (services.hostName == services.lanEdgeHost) [
          {
            name = "homepage";
            address = "https://${services.domain}/";
            module = "healthy";
            service = "homepage";
          }
        ];
      settings = pkgs.writeText "fleet-health-metrics.json" (
        builtins.toJSON {
          disks = cfg.disks;
          requiredUnits =
            map (name: "container@${name}.service") (
              lib.attrNames (lib.filterAttrs (_: container: container.autoStart) config.containers)
            )
            ++ lib.optional config.services.traefik.enable "traefik.service";
          exports = lib.attrNames config.modules.backup.exports;
          claroReplicas = config.systemd.services.restic-copy-claro.environment.CLARO_REPLICAS or "";
          probes = map (probe: probe.service) probes;
        }
      );
      collector = pkgs.writeShellApplication {
        name = "fleet-health-metrics";
        runtimeInputs = [
          pkgs.python3
          pkgs.systemd
          pkgs.btrfs-progs
          config.modules.fleet-unit-state.snapshot
          config.modules.fleet-reboot.predicate
        ];
        text = ''
          exec python3 -P ${../scripts/fleet-health-metrics.py} ${settings} "$@"
        '';
      };
      unit = disks: {
        description =
          if disks then
            "Export mounted filesystem health facts"
          else
            "Export fleet health facts for Grafana Cloud";
        after = [ "local-fs.target" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${lib.getExe collector}${lib.optionalString disks " --disks"}";
          StateDirectory = "fleet-health-metrics";
          StateDirectoryMode = "0700";
          TimeoutStartSec = "90s";
          UMask = "0022";
        };
      };
    in
    {
      options.modules.monitoring.health.disks = lib.mkOption {
        default = [ ];
        type = lib.types.listOf (
          lib.types.submodule {
            options = {
              mount = lib.mkOption { type = lib.types.str; };
              warn = lib.mkOption { type = lib.types.ints.between 0 100; };
              crit = lib.mkOption { type = lib.types.ints.between 0 100; };
              sleeping = lib.mkOption {
                type = lib.types.bool;
                default = false;
              };
            };
          }
        );
        description = "Filesystem thresholds; unmounted sleeping media retain their last observed values without being accessed.";
      };
      config = {
        assertions = [
          {
            assertion = lib.all (disk: disk.warn < disk.crit) cfg.disks;
            message = "Monitoring disk warning thresholds must be below critical thresholds";
          }
        ];
        systemd.services.fleet-health-metrics = unit false;
        systemd.services.fleet-disk-metrics = unit true;
        systemd.timers.fleet-health-metrics = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "30s";
            OnUnitActiveSec = "60s";
          };
        };
        systemd.timers.fleet-disk-metrics = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "30s";
            OnUnitActiveSec = "15min";
          };
        };
        environment.etc."alloy/config.alloy".text = lib.mkAfter (
          lib.optionalString (probes != [ ]) ''
            prometheus.exporter.blackbox "services" {
              config = ${
                builtins.toJSON (
                  builtins.toJSON {
                    modules = {
                      healthy = {
                        prober = "http";
                        timeout = "6s";
                        http = {
                          follow_redirects = false;
                          valid_status_codes = [ 200 ];
                          preferred_ip_protocol = "ip4";
                        };
                      };
                      backend = {
                        prober = "http";
                        timeout = "6s";
                        http = {
                          follow_redirects = false;
                          valid_status_codes = [
                            200
                            301
                            302
                            303
                            307
                            308
                            401
                            403
                          ];
                          preferred_ip_protocol = "ip4";
                        };
                      };
                    };
                  }
                )
              }
              targets = [${
                lib.concatMapStringsSep "" (probe: ''
                  { ${lib.concatStringsSep ", " (lib.mapAttrsToList (k: v: "${k} = ${builtins.toJSON v}") probe)} },
                '') probes
              }]
            }
            prometheus.scrape "service_health" {
              targets = prometheus.exporter.blackbox.services.targets
              forward_to = [prometheus.relabel.probe_budget.receiver]
              scrape_interval = "60s"
              scrape_timeout = "10s"
              job_name = "fleet-service-health"
            }
            prometheus.relabel "probe_budget" {
              forward_to = [prometheus.remote_write.cloud.receiver]
              rule {
                source_labels = ["__name__"]
                regex = "probe_success|probe_duration_seconds|probe_http_status_code|probe_ssl_earliest_cert_expiry|up"
                action = "keep"
              }
            }
          ''
        );
      };
    };
}
