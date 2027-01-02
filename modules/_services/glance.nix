{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.modules.services;
  servicesLib = import ./lib.nix { inherit lib pkgs; };
  service = cfg.definitions.glance;
  lanEdge = cfg.hostAddresses.${cfg.lanEdgeHost};
  redditProxy = servicesLib.serviceUrl cfg config "reddit-proxy";
  monitorHosts =
    viaLan:
    lib.mapAttrsToList (_: site: "${site.hostname}.${cfg.domain}") (
      lib.filterAttrs (
        _: site:
        site.monitor && site.lanEdge == viaLan && (site.healthcheck != null || !site.monitorThroughIngress)
      ) cfg.definitions
    );
in
{
  networking.firewall = {
    extraInputRules = ''iifname "ve-glance" ip daddr ${cfg.bridgePrefix}.1 tcp dport 443 accept comment "Glance local HTTPS service probes"'';
    extraForwardRules = ''
      iifname "ve-glance" oifname "tailscale0" ip daddr ${lanEdge} tcp dport 443 accept comment "Glance LAN edge probes"
      iifname "ve-glance" oifname "tailscale0" ip daddr ${
        servicesLib.serviceAddress cfg config "reddit-proxy"
      } tcp dport ${toString cfg.definitions.reddit-proxy.port} accept comment "Glance Reddit proxy"
    '';
  };

  containers.glance = servicesLib.mkContainer {
    inherit cfg;
    privateUsers = "pick";
    bindMounts = {
      "/assets" = {
        hostPath = "/home/containers/config/glance/assets";
        isReadOnly = true;
      };
    };
    extraConfig = {
      networking.hosts = {
        "${config.containers.glance.localAddress}" = [ cfg.domain ];
        "${cfg.bridgePrefix}.1" = monitorHosts false;
        "${lanEdge}" = monitorHosts true;
      };

      services.glance = {
        enable = true;
        openFirewall = true;
        settings = {
          server = {
            host = "0.0.0.0";
            port = service.port;
            assets-path = "/assets";
          };
          theme = {
            background-color = lib.mkForce "50 1 6";
            primary-color = lib.mkForce "24 97 58";
            negative-color = lib.mkForce "209 88 54";
          };
          branding = {
            hide-footer = true;
            custom-footer = ''<p>Powered by <a href="https://github.com/glanceapp/glance">Glance</a></p>'';
            logo-text = "R";
            favicon-url = "/assets/favicon.svg";
          };
          pages = [
            {
              name = "Home";
              hide-desktop-navigation = true;
              columns = [
                {
                  size = "small";
                  widgets = [
                    {
                      type = "clock";
                      hide-header = true;
                      hour-format = "24h";
                    }
                    {
                      type = "weather";
                      hide-header = true;
                      location = "Buenos Aires, Argentina";
                      units = "metric";
                      hour-format = "24h";
                    }
                    {
                      type = "server-stats";
                      hide-header = true;
                      servers = [
                        {
                          type = "local";
                          name = "Host";
                          mountpoints = {
                            "/" = {
                              name = "SSD";
                            };
                            "/config" = {
                              hide = true;
                            };
                            "/nix/store" = {
                              hide = true;
                            };
                            "/nix/var/nix/daemon-socket" = {
                              hide = true;
                            };
                            "/nix/var/nix/db" = {
                              hide = true;
                            };
                            "/nix/var/nix/gcroots" = {
                              hide = true;
                            };
                            "/nix/var/nix/profiles" = {
                              hide = true;
                            };
                            "/run/host/os-release" = {
                              hide = true;
                            };
                            "/etc/localtime" = {
                              hide = true;
                            };
                          };
                        }
                      ];
                    }
                  ];
                }
                {
                  size = "full";
                  widgets = [
                    {
                      type = "monitor";
                      hide-header = true;
                      title = "Services";
                      sites = servicesLib.monitorSites cfg config ++ [
                        {
                          title = "grafana";
                          url = "${config.modules.monitoring.cloudUrl}/d/fleet-overview/fleet-overview";
                          check-url = "${config.modules.monitoring.cloudUrl}/api/health";
                          timeout = "10s";
                        }
                      ];
                    }
                    {
                      type = "split-column";
                      widgets = [
                        {
                          type = "group";
                          widgets = [
                            { type = "hacker-news"; }
                            { type = "lobsters"; }
                          ];
                        }
                        {
                          type = "group";
                          widgets = [
                            {
                              type = "reddit";
                              subreddit = "selfhosted";
                              proxy = redditProxy;
                            }
                            {
                              type = "reddit";
                              subreddit = "homelab";
                              proxy = redditProxy;
                            }
                          ];
                        }
                      ];
                    }
                  ];
                }
                {
                  size = "small";
                  widgets = [
                    {
                      type = "bookmarks";
                      hide-header = true;
                      groups = [
                        {
                          title = "Contact";
                          color = "200 50 50";
                          links = [
                            {
                              title = "Mail";
                              url = "mailto:me@${cfg.domain}";
                            }
                            {
                              title = "Github";
                              url = "https://github.com/repparw";
                            }
                          ];
                        }
                      ];
                    }
                    {
                      type = "markets";
                      hide-header = true;
                      markets = [
                        {
                          symbol = "SPY";
                          name = "S&P 500";
                        }
                        {
                          symbol = "BTC-USD";
                          name = "Bitcoin";
                        }
                        {
                          symbol = "NVDA";
                          name = "NVIDIA";
                        }
                        {
                          symbol = "AAPL";
                          name = "Apple";
                        }
                        {
                          symbol = "MSFT";
                          name = "Microsoft";
                        }
                      ];
                    }
                  ];
                }
              ];
            }
          ];
        };
      };
    };
  };
}
