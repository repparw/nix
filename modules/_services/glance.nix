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
in
{
  containers.glance = servicesLib.mkContainer {
    inherit cfg;
    name = "glance";
    privateUsers = "pick";
    bindMounts = {
      "/assets" = {
        hostPath = "/home/containers/config/glance/assets";
        isReadOnly = true;
      };
    };
    extraConfig = {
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
                              # Reddit blocks unauthenticated API access
                              # from Epsilon's datacenter IP and shut down
                              # public .rss feeds (2026-11-17), so route
                              # through the reddit-only CONNECT proxy on
                              # Pi (residential egress, Tailscale-only).
                              # Needs the guest-token challenge to honor
                              # `proxy`: glanceapp/glance#1142, applied
                              # temporarily by
                              # modules/aspects/upstream/glance-reddit-proxy.nix
                              # until nixpkgs pins a fixed release. The
                              # guest-token flow itself is expected to
                              # break when Reddit closes public API
                              # access (2027-01-12 / 2027-03).
                              proxy = "http://${cfg.hostAddresses.pi}:${toString cfg.definitions.reddit-proxy.port}";
                            }
                            {
                              type = "reddit";
                              subreddit = "homelab";
                              proxy = "http://${cfg.hostAddresses.pi}:${toString cfg.definitions.reddit-proxy.port}";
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
