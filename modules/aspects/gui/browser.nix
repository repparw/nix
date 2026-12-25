{
  inputs,
  lib,
  ...
}:
let
  chromiumExtensionIds = lib.attrValues {
    bitwarden = "nngceckbapebfimnlniiiahkandclblb";
    vimiumC = "hfjbmagddngcpeloejdejnfgbamkjaeg";
  };
  retiredVimiumId = "dbepggeogbaibhgnhhndojpepiihcmeb";

  youTubeExtensionIds = lib.attrValues {
    sponsorBlock = "mnjggcdmjocbbbhaepdhchncahnbgone";
    deArrow = "enamippconapkdmgfgjchkhakpfinmaj";
    improvedTube = "bnomihfieiccainjcjblhegjgglakjdd";
  };

  youTubeHosts = [
    "youtube.com"
    "www.youtube.com"
    "m.youtube.com"
    "youtu.be"
  ];

  mkIsYouTubeUrl = schemeRegex: ''
    is_youtube_url() {
      local url="$1" host=""
      if [[ "$url" =~ ${schemeRegex}([^/?#\\@:]+)(:[0-9]+)?([/?#]|$) ]]; then
        host="''${BASH_REMATCH[1]}"
      fi
      host="''${host,,}"
      case "$host" in
        ${lib.concatStringsSep " | " youTubeHosts}) return 0 ;;
        *) return 1 ;;
      esac
    }
  '';

  heliumProxyPlaceholderUrl = "https://update-url-to-be-replaced.qjz9zk";
in
{
  flake-file.inputs.firefox-addons = {
    url = "github:petrkozorezov/firefox-addons-nix";
    inputs.flake-utils.follows = "flake-utils";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  flake-file.inputs.helium-nix = {
    url = "github:oxcl/nix-flake-helium-browser";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  perSystem = { pkgs, ... }: {
    checks.chromium-policy-mode =
      let
        etc = inputs.self.nixosConfigurations.alpha.config.environment.etc;
        copied =
          name:
          let
            path = "chromium/policies/managed/${name}.json";
          in
          lib.assertMsg (etc.${path}.mode == "0644") "Alpha must copy /etc/${path} for policy reloads";
      in
      assert lib.all copied [
        "extra"
        "helium-nixos"
      ];
      pkgs.runCommandLocal "check-chromium-policy-mode" { } "touch $out";
  };

  den.aspects.gui.provides.browser = {
    nixos = {
      nixpkgs.overlays = [
        inputs.firefox-addons.overlays.default
        (final: prev: {
          firefox-addons = final.lib.mapAttrs (
            name: pkg:
            pkg.overrideAttrs (old: {
              meta = old.meta // {
                license = final.lib.licenses.unfree;
              };
            })
          ) prev.firefox-addons;
        })
      ];

      environment.etc."chromium/policies/managed/helium-nixos.json".mode = "0644";
      environment.etc."chromium/policies/managed/helium-nixos.json".text = builtins.toJSON {
        BrowserSignin = 0;
        PasswordManagerEnabled = false;
        ExtensionSettings =
          lib.genAttrs chromiumExtensionIds (_: {
            installation_mode = "normal_installed";
            update_url = heliumProxyPlaceholderUrl;
          })
          // {
            ${retiredVimiumId}.installation_mode = "removed";
          };
      };
    };

    homeManager =
      {
        pkgs,
        config,
        osConfig,
        lib,
        ...
      }:
      let
        heliumPackage =
          (inputs.helium-nix.packages.${pkgs.stdenv.hostPlatform.system}.helium.override {
            flags = config.programs.helium.flags;
          }).overrideAttrs
            (old: {
              postInstall = (old.postInstall or "") + ''
                sed -i '/^MimeType=/d' "$out/share/applications/helium.desktop"
              '';
            });

        heliumYouTube = pkgs.writeShellApplication {
          name = "helium-youtube";
          runtimeInputs = [
            heliumPackage
            pkgs.coreutils
            pkgs.curl
            pkgs.jq
            pkgs.ndrop
            pkgs.sqlite
            pkgs.websocat
          ];
          text = mkIsYouTubeUrl "^https?://" + builtins.readFile ../../scripts/helium-youtube.sh;
        };

        urlRouter = pkgs.writeShellScriptBin "url-router" ''
          ${mkIsYouTubeUrl "^https?://"}

          for url in "$@"; do
            if is_youtube_url "$url"; then
              ${heliumYouTube}/bin/helium-youtube "$url"
            else
              nohup firefox "$url" >/dev/null 2>&1 &
            fi
          done
        '';

        browserDesktopEntryDefaults = {
          genericName = "Web Browser";
          icon = "${heliumPackage}/share/icons/hicolor/256x256/apps/helium.png";
          terminal = false;
          categories = [
            "Network"
            "WebBrowser"
          ];
        };

        hasStylix = config.lib ? stylix;
        readerColors = if hasStylix then config.lib.stylix.colors.withHashtag else null;

        readerPalette = {
          "--bg" = "base00";
          "--accent-bg" = "base01";
          "--text" = "base05";
          "--border" = "base02";
          "--accent" = "base05";
          "--accent-hover" = "base0E";
          "--code" = "base05";
          "--preformatted" = "base05";
          "--code-bg" = "base01";
          "--code-border" = "base02";
          "--selection" = "base02";
          "--disabled" = "base01";
        };

        tridactylReaderCss =
          if readerColors == null then
            null
          else
            ''
              :root {
                  color-scheme: dark;

                  --sans-font: system-ui, -apple-system, sans-serif;
                  --mono-font: ui-monospace, "SFMono-Regular", Menlo, Consolas, monospace;
                  --standard-border-radius: 0.6rem;
                  --radius: 0.6rem;

              ${lib.concatStringsSep "\n" (
                lib.mapAttrsToList (name: base: "    ${name}: ${readerColors.${base}};") readerPalette
              )}

                  --text-light: color-mix(in srgb, var(--text) 70%, ${readerColors.base04} 30%);
                  --text-muted: var(--text-light);
                  --text-faint: color-mix(in srgb, var(--text) 70%, ${readerColors.base03} 30%);

                  --marked: transparent;

                  --font-size: calc(16px + 0.25vw);
                  --line-height: 1.6;
                  --content-width: 38em;
                  --p-spacing: 1rem;
              }

            ''
            + builtins.readFile ./tridactyl-reader.css;
      in
      {
        imports = [ inputs.helium-nix.homeModules.default ];

        home.backup.paths = [
          ".config/net.imput.helium/Default/Bookmarks"
          ".config/net.imput.helium/Default/Preferences"
          ".config/net.imput.helium/Default/Sessions"
          ".config/net.imput.helium/Local State"
        ];

        home.packages = [
          (pkgs.writeShellScriptBin "helium-ecoportal" ''
            exec ${heliumPackage}/bin/helium \
              --user-data-dir="''${XDG_CONFIG_HOME:-$HOME/.config}/helium-ecoportal" \
              --class=helium-ecoportal \
              "$@"
          '')
          heliumYouTube
          urlRouter
          (pkgs.writers.writePython3Bin "webapp" { flakeIgnore = [ "E501" ]; } ''
            import os
            import sys
            from urllib.parse import urlsplit

            if len(sys.argv) < 3:
                sys.exit("usage: webapp <app-id> <url> [helium args...]")
            app_id, url, *flags = sys.argv[1:]
            parsed = urlsplit(url)
            host = parsed.hostname or ""
            if ":" in host:
                host = f"[{host}]"
            app_name = f"{host}_{parsed.path or '/'}".replace("/", "_").replace(" ", "_")
            chrome_id = f"chrome-{app_name}-Default" if host else app_id
            os.execv("${pkgs.ndrop}/bin/ndrop", [
                "ndrop", "-F", "-c", chrome_id,
                "${heliumPackage}/bin/helium", f"--app={url}", *flags,
            ])
          '')
        ];

        xdg.desktopEntries.helium-ecoportal = browserDesktopEntryDefaults // {
          name = "Helium (ecoPortal)";
          comment = "Isolated Helium profile for ecoPortal work";
          exec = "helium-ecoportal %U";
          settings.StartupWMClass = "helium-ecoportal";
        };

        xdg.desktopEntries.helium-youtube = browserDesktopEntryDefaults // {
          name = "Helium (YouTube)";
          comment = "Isolated Helium profile for YouTube";
          exec = "helium-youtube %U";
          settings = {
            StartupWMClass = "chrome-www.youtube.com__-Default";
            NoDisplay = "true";
          };
          actions.setup = {
            name = "Set up Helium and manage YouTube extensions";
            exec = "helium-youtube --setup";
          };
        };

        xdg.desktopEntries.url-router = browserDesktopEntryDefaults // {
          name = "URL Router";
          comment = "Route YouTube links to isolated Helium, other links to Firefox";
          exec = "${urlRouter}/bin/url-router %U";
          mimeType = [
            "x-scheme-handler/http"
            "x-scheme-handler/https"
          ];
          settings.NoDisplay = "true";
        };

        xdg.mimeApps = {
          enable = true;
          defaultApplications = {
            "x-scheme-handler/http" = "url-router.desktop";
            "x-scheme-handler/https" = "url-router.desktop";
          };
        };

        xdg.configFile =
          lib.genAttrs (map (id: "helium-youtube/External Extensions/${id}.json") youTubeExtensionIds)
            (_: {
              text = builtins.toJSON {
                external_update_url = heliumProxyPlaceholderUrl;
              };
            });

        home.file = {
          ".config/vimium-c/settings.json".source = ./vimium-c.json;
          ".config/tridactyl/themes/stylix.css" = lib.mkIf hasStylix {
            text = tridactylReaderCss;
          };
          ".config/tridactyl/tridactylrc".text = ''
            " General Settings
            set configversion 2.0
            set newtab about:blank
            set markjumpnoisy false
            set modeindicatormodes.ignore false
            set theme midnight
            set editorcmd xdg-terminal-exec -- nvim
            set smoothscroll true
            set tabsort mru

            set searchurls.n https://mynixos.com/search?q=%s
            set searchurls., https://search.nixos.org/packages?channel=unstable&query=%s

            " Binds
            bind ;c hint -c [class*="expand"],[class*="togg"],[class="comment_folder"]

            alias xdgopen js -p tri.excmds.shellescape(JS_ARG).then(url => tri.excmds.exclaim_quiet('xdg-open ' + url))
            bind ;y hint -W xdgopen

            unbind <F1>
            unbind <C-e>

            bind gd tabdetach

            bind J tabnext --nowrap
            bind K tabprev --nowrap

            bind gr reader

            " Subconfig binds
            bindurl .*.youtube.com/watch yy composite urlmodify_js -Q list | urlmodify_js -Qu index | urlmodify_js -ru .*\.youtube\.com/watch\?v= https://youtu.be/ | clipboard yank
            bindurl www.youtube.com gm urlmodify -t www music

            unbindurl x.com j
            unbindurl x.com k

            " Subconfig Settings
            seturl youtube.com modeindicator false
            ${lib.optionalString (
              osConfig.modules.services.domain or null != null
            ) "seturl jellyfin.${osConfig.modules.services.domain} modeindicator false"}

            " Reader theme (must run after the seturl lines above: colourscheme's
            " seturl is shimmed to the active tab's content script, which is only
            " guaranteed to be loaded by the end of the rc).
            colourscheme --module=reader stylix
          '';
        };
        programs = {
          firefox = {
            enable = true;
            nativeMessagingHosts = [ pkgs.tridactyl-native ];

            policies = {
              CaptivePortal = false;
              DisableAppUpdate = true;
              DisableFirefoxStudies = true;
              DisablePocket = true;
              DisableProfileImport = true;
              DisableTelemetry = true;
              HardwareAcceleration = true;
              NoDefaultBookmarks = true;
              OverrideFirstRunPage = "";
              OverridePostUpdatePage = "";
              PasswordManagerEnabled = false;
              OfferToSaveLogins = false;
              OfferToSaveLoginsDefault = false;
              Preferences = {
                "browser.translations.automaticallyPopup" = false;
                "datareporting.policy.firstRunURL" = "";
                "extensions.autoDisableScopes" = 0;
                "network.trr.mode" = 5;
                "toolkit.legacyUserProfileCustomizations.stylesheets" = true;
                "sidebar.verticalTabs" = true;
                "sidebar.visibility" = "expand-on-hover";
                "sidebar.animation.expand-on-hover.delay-duration-ms" = 0;
                "sidebar.animation.expand-on-hover.duration-ms" = 0;
              };
            };

            profiles = {
              default = {
                id = 0;
                path = "default";
                userChrome = ''
                  #sidebar-button { display: none !important; }
                '';
                extensions = with pkgs.firefox-addons; {
                  force = true;
                  settings = {
                    "uBlock0@raymondhill.net".settings = {
                      "selectedFilterLists" = [
                        "user-filters"
                        "ublock-filters"
                        "ublock-badware"
                        "ublock-privacy"
                        "ublock-quick-fixes"
                        "ublock-unbreak"
                        "easylist"
                        "easyprivacy"
                        "urlhaus-1"
                        "plowe-0"
                        "adguard-other-annoyances"
                        "adguard-popup-overlays"
                        "adguard-widgets"
                      ];
                      "whitelist" = [
                        "chrome-extension-scheme"
                        "meet.google.com"
                        "moz-extension-scheme"
                      ];
                    };
                    "addon@darkreader.org".settings = {
                      schemeVersion = 0;
                      enabled = true;
                      fetchNews = true;
                      theme = {
                        mode = 1;
                        brightness = 100;
                        contrast = 100;
                        grayscale = 0;
                        sepia = 0;
                        useFont = false;
                        textStroke = 0;
                        engine = "dynamicTheme";
                        darkSchemeBackgroundColor = "#181a1b";
                        darkSchemeTextColor = "#e8e6e3";
                        lightSchemeBackgroundColor = "#dcdad7";
                        lightSchemeTextColor = "#181a1b";
                        scrollbarColor = "";
                        selectionColor = "auto";
                        styleSystemControls = false;
                        lightColorScheme = "Default";
                        darkColorScheme = "Default";
                        immediateModify = false;
                      };
                      presets = [ ];
                      customThemes = [ ];
                      enabledByDefault = true;
                      enabledFor = [ ];
                      disabledFor = [ ];
                      changeBrowserTheme = false;
                      syncSettings = true;
                      syncSitesFixes = true;
                      automation.enabled = false;
                      previewNewDesign = true;
                      previewNewestDesign = false;
                      enableForPDF = true;
                      enableForProtectedPages = false;
                      enableContextMenus = false;
                      detectDarkTheme = true;
                      notifyOfNews = false;
                    };
                  };
                  packages = [
                    tridactyl-vim
                    ublock-origin
                    darkreader
                    bitwarden-password-manager
                    refined-github-
                    raindropio
                    aw-watcher-web
                  ];
                };
                search = {
                  force = true;
                  engines = {
                    "Nix options" = {
                      urls = [ { template = "https://mynixos.com/search?q={searchTerms}"; } ];
                      definedAliases = [ "n" ];
                    };
                    "Nixpkgs" = {
                      urls = [ { template = "https://search.nixos.org/packages?channel=unstable&query={searchTerms}"; } ];
                      definedAliases = [
                        "np"
                        ","
                      ];
                    };
                    "IMDb" = {
                      urls = [ { template = "https://www.imdb.com/find?q={searchTerms}&s=all"; } ];
                      definedAliases = [ "imdb" ];
                    };
                    "youtube" = {
                      urls = [ { template = "https://www.youtube.com/results?search_query={searchTerms}"; } ];
                      definedAliases = [ "y" ];
                    };
                    "GitHub" = {
                      urls = [ { template = "https://github.com/search?q={searchTerms}"; } ];
                      definedAliases = [ "gh" ];
                    };
                  };
                  default = "google";
                };
              };
            };
          };

          helium = {
            enable = true;
            package = heliumPackage;
            flags = [
              "--ozone-platform-hint=auto"
              "--force-renderer-accessibility"
            ];
          };
        };
      };
  };
}
