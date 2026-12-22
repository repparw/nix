{
  inputs,
  lib,
  ...
}:
let
  heliumExtensionIds = [
    "nngceckbapebfimnlniiiahkandclblb" # Bitwarden
    "hfjbmagddngcpeloejdejnfgbamkjaeg" # Vimium C
  ];

  # YouTube-only extensions (SponsorBlock, DeArrow, ImprovedTube). These
  # are installed only in the isolated helium-youtube profile through
  # External Extensions files (see xdg.configFile below), not by the
  # global policy in /etc/chromium/policies/managed/helium-nixos.json.
  heliumYouTubeExtensionIds = [
    "mnjggcdmjocbbbhaepdhchncahnbgone"
    "enamippconapkdmgfgjchkhakpfinmaj"
    "bnomihfieiccainjcjblhegjgglakjdd"
  ];

  youTubeHosts = [
    "youtube.com"
    "www.youtube.com"
    "m.youtube.com"
    "youtu.be"
  ];

  youTubeSchemeRegex = "^https?://";
  urlRouterSchemeRegex = "^[A-Za-z][A-Za-z0-9+.-]*://";

  mkIsYouTubeUrl = schemeRegex: ''
    is_youtube_url() {
      local url="$1" host=""
      if [[ "$url" =~ ${schemeRegex}([^/?#]+) ]]; then
        host="''${BASH_REMATCH[1]}"
      fi
      host="''${host##*@}"
      host="''${host%%:*}"
      host="''${host,,}"
      case "$host" in
        ${lib.concatStringsSep " | " youTubeHosts}) return 0 ;;
        *) return 1 ;;
      esac
    }
  '';

in
{
  flake-file.inputs.ardia = {
    url = "github:ardia-browser/ardia";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  flake-file.inputs.ardia-hm = {
    url = "github:DnzzL/ardia-flake";
    inputs.nixpkgs.follows = "nixpkgs";
    inputs.home-manager.follows = "home-manager";
  };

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
    packages = lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
      ardia = inputs.ardia.packages.x86_64-linux.default;
    };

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
      pkgs.runCommand "check-chromium-policy-mode" { } "touch $out";

    checks.youtube-url-matcher = pkgs.runCommand "check-youtube-url-matcher" { } ''
      set -euo pipefail

      assert_match() {
        local mode="$1" url="$2"
        if ! is_youtube_url "$url"; then
          printf '%s: expected match for %s\n' "$mode" "$url" >&2
          exit 1
        fi
      }

      assert_reject() {
        local mode="$1" url="$2"
        if is_youtube_url "$url"; then
          printf '%s: expected rejection for %s\n' "$mode" "$url" >&2
          exit 1
        fi
      }

      ${mkIsYouTubeUrl youTubeSchemeRegex}

      assert_match helium-youtube "https://youtube.com/watch?v=dQw4w9WgXcQ"
      assert_match helium-youtube "http://www.youtube.com/watch?v=dQw4w9WgXcQ"
      assert_match helium-youtube "https://m.youtube.com/shorts/abc"
      assert_match helium-youtube "https://youtu.be/dQw4w9WgXcQ"
      assert_match helium-youtube "https://WWW.YouTube.COM/watch?v=1"
      assert_match helium-youtube "https://user:pass@www.youtube.com/watch?v=1"
      assert_match helium-youtube "https://www.youtube.com:443/watch?v=1"
      assert_match helium-youtube "https://alice@YouTu.Be:8443/abc?t=10#top"

      assert_reject helium-youtube "https://music.youtube.com/watch?v=1"
      assert_reject helium-youtube "https://studio.youtube.com/"
      assert_reject helium-youtube "https://evil-youtube.com/watch?v=1"
      assert_reject helium-youtube "https://youtube.com.evil.example/watch?v=1"
      assert_reject helium-youtube "https://example.com/?next=https://youtube.com/"
      assert_reject helium-youtube "custom+scheme://www.youtube.com/watch?v=1"
      assert_reject helium-youtube "web+yt://youtu.be/abc"
      assert_reject helium-youtube "ftp://youtube.com/watch?v=1"
      assert_reject helium-youtube "123://youtube.com/watch?v=1"
      assert_reject helium-youtube "://youtube.com/watch?v=1"
      assert_reject helium-youtube "youtube.com/watch?v=1"
      assert_reject helium-youtube ""

      ${mkIsYouTubeUrl urlRouterSchemeRegex}

      assert_match url-router "https://www.youtube.com/watch?v=1"
      assert_match url-router "custom+scheme://www.youtube.com/watch?v=1"
      assert_match url-router "web+yt://alice@YouTu.Be:8443/abc"
      assert_match url-router "ftp://youtube.com/watch?v=1"

      assert_reject url-router "https://music.youtube.com/watch?v=1"
      assert_reject url-router "custom+scheme://music.youtube.com/watch?v=1"
      assert_reject url-router "https://example.com/"
      assert_reject url-router "123://youtube.com/watch?v=1"
      assert_reject url-router "://youtube.com/watch?v=1"
      assert_reject url-router "youtube.com/watch?v=1"
      assert_reject url-router ""

      touch "$out"
    '';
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

      # We generate this file ourselves. Chromium needs a fresh mtime to
      # settle policy reloads, so copy it even after NixOS fixes its files.
      environment.etc."chromium/policies/managed/helium-nixos.json".mode = "0644";
      environment.etc."chromium/policies/managed/helium-nixos.json".text = builtins.toJSON {
        BrowserSignin = 0;
        PasswordManagerEnabled = false;
        ExtensionSettings =
          lib.genAttrs heliumExtensionIds (_: {
            installation_mode = "normal_installed";
            # Helium rewrites this Web Store URL to its extension proxy. The
            # Google URL bypasses that rewrite and stalls policy installs.
            update_url = "https://update-url-to-be-replaced.qjz9zk";
          })
          // {
            # Retire Vimium in existing profiles so both extensions cannot handle the same keys.
            "dbepggeogbaibhgnhhndojpepiihcmeb".installation_mode = "removed";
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
        ardiaPackage = inputs.ardia.packages.x86_64-linux.default;
        heliumPackage =
          (inputs.helium-nix.packages.${pkgs.stdenv.hostPlatform.system}.helium.override {
            flags = config.programs.helium.flags;
          }).overrideAttrs
            (old: {
              postInstall = (old.postInstall or "") + ''
                sed -i '/^MimeType=/d' "$out/share/applications/helium.desktop"
              '';
            });

        # Owns the dedicated YouTube Helium --app window. Always launches with
        # --app=https://www.youtube.com so its Wayland app-id stays
        # chrome-www.youtube.com__-Default (niri rule + ndrop matching), and
        # navigates later watch URLs in place over CDP (--remote-debugging-port=0).
        heliumYouTube = pkgs.writeShellApplication {
          name = "helium-youtube";
          runtimeInputs = [
            heliumPackage
            pkgs.coreutils
            pkgs.curl
            pkgs.jq
            pkgs.ndrop
            pkgs.websocat
          ];
          text = ''
            profile_dir="''${XDG_CONFIG_HOME:-$HOME/.config}/helium-youtube"
            home_url="https://www.youtube.com"
            app_id="chrome-www.youtube.com__-Default"

            if [[ "''${1:-}" == "--setup" ]]; then
              exec helium --user-data-dir="$profile_dir" chrome://extensions
            fi

            url=""
            for arg in "$@"; do
              case "$arg" in
                --app=*) url="''${arg#--app=}" ;;
                -*) ;;
                *) url="$arg" ;;
              esac
            done

            ${mkIsYouTubeUrl youTubeSchemeRegex}

            if [[ -n "$url" ]] && ! is_youtube_url "$url"; then
              printf 'helium-youtube: refusing non-YouTube URL: %s\n' "$url" >&2
              exit 2
            fi

            get_ws_url() {
              local port
              [[ -r "$profile_dir/DevToolsActivePort" ]] || return 1
              read -r port < "$profile_dir/DevToolsActivePort" || return 1
              [[ "$port" =~ ^[0-9]+$ ]] || return 1
              curl -fsS --max-time 1 "http://127.0.0.1:$port/json/list" 2>/dev/null \
                | jq -re '(map(select(.type == "page" and (.url | contains("youtube.com"))))[0] // map(select(.type == "page"))[0]).webSocketDebuggerUrl // empty' 2>/dev/null
            }

            focus_window() {
              ndrop -F -c "$app_id" true >/dev/null 2>&1 || true
            }

            navigate() {
              local ws="$1" target="$2" payload reply
              payload=$(jq -nc --arg url "$target" '{id: 1, method: "Page.navigate", params: {url: $url}}')
              reply=$(printf '%s\n' "$payload" | websocat -1 --text --no-close "$ws" 2>/dev/null) || return 1
              [[ -n "$reply" ]] || return 1
              jq -e '(.error == null) and (.result.errorText == null)' <<<"$reply" >/dev/null 2>&1
            }

            if ws=$(get_ws_url); then
              if [[ -z "$url" ]]; then
                focus_window
                exit 0
              fi
              if navigate "$ws" "$url"; then
                focus_window
                exit 0
              fi
              echo "helium-youtube: navigation failed" >&2
              exit 3
            fi

            rm -f "$profile_dir/DevToolsActivePort"
            nohup helium --user-data-dir="$profile_dir" --app="$home_url" --remote-debugging-port=0 >/dev/null 2>&1 &

            if [[ -z "$url" || "$url" == "$home_url" ]]; then
              exit 0
            fi

            for _ in $(seq 1 60); do
              if ws=$(get_ws_url) && navigate "$ws" "$url"; then
                focus_window
                exit 0
              fi
              sleep 0.25
            done

            echo "helium-youtube: timed out waiting for YouTube window" >&2
            exit 3
          '';
        };

        # Default handler for http/https links opened by other apps
        # (for example ZapFast via xdg-open). YouTube links open as a
        # frameless --app window in the isolated helium-youtube
        # profile; music.youtube.com is excluded and falls through to
        # Firefox with every other host.
        urlRouter = pkgs.writeShellScriptBin "url-router" ''
          ${mkIsYouTubeUrl urlRouterSchemeRegex}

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

        # Simple.css / reader variables mapped onto the base16 palette, per the
        # Stylix style guide: base00 background, base01 alternate background,
        # base02 selection/border, base05 text. The secondary and faint text
        # roles are mixed with base05 below to keep them readable even when
        # base03/base04 are close to the background.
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

        # Tridactyl reader theme derived from the Stylix base16 palette. Keeps
        # the Obsidian reader typography (system-ui, 16px, 1.6 line height,
        # 38em measure, heading scale) but takes every color from the scheme
        # configured in modules/aspects/style.nix.
        tridactylReaderCss =
          if readerColors == null then
            null
          else
            ''
              /*
               * Tridactyl reader theme derived from the Stylix palette.
               *
               * Tridactyl injects this file as a <style> element inside the
               * #reader-content iframe, after reader.css and content.css, so
               * these rules override Simple.css.
               */

              :root {
                  color-scheme: dark;

                  --sans-font: system-ui, -apple-system, sans-serif;
                  --mono-font: ui-monospace, "SFMono-Regular", Menlo, Consolas, monospace;
                  --standard-border-radius: 0.6rem;
                  --radius: 0.6rem;

              ${lib.concatStringsSep "\n" (
                lib.mapAttrsToList (name: base: "    ${name}: ${readerColors.${base}};") readerPalette
              )}

                  /* Keep reader metadata, captions, and list markers readable. */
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
        imports = [
          inputs.helium-nix.homeModules.default
          inputs.ardia-hm.homeModules.default
        ];

        # Keep bookmarks, preferences and sessions without cookies or tracking databases.
        home.backup.paths = [
          ".config/net.imput.helium/Default/Bookmarks"
          ".config/net.imput.helium/Default/Preferences"
          ".config/net.imput.helium/Default/Sessions"
          ".config/net.imput.helium/Local State"
        ];

        home.packages = lib.optional (pkgs.stdenv.hostPlatform.system == "x86_64-linux") ardiaPackage ++ [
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
          # The launcher always creates the window with --app=https://www.youtube.com,
          # so Chromium derives this app-id for it.
          settings.StartupWMClass = "chrome-www.youtube.com__-Default";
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

        # Chromium reads <user-data-dir>/External Extensions/<id>.json
        # for per-profile installs. The helium-youtube wrapper points
        # --user-data-dir at this directory, so these three extensions
        # install only there. The placeholder update URL mirrors the
        # global policy above.
        xdg.configFile =
          lib.genAttrs (map (id: "helium-youtube/External Extensions/${id}.json") heliumYouTubeExtensionIds)
            (_: {
              text = builtins.toJSON {
                external_update_url = "https://update-url-to-be-replaced.qjz9zk";
              };
            });

        home.file = {
          # Import manually in personal Helium. Extension policy applies to every profile.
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
                    # ActivityWatch web extension: enrolled only in this
                    # personal Firefox profile, never by global policy
                    # (Helium gets no enrollment). Its bucket id is the
                    # same for every Firefox profile on this host, so
                    # never enable it in a work profile: bucket filtering
                    # cannot separate mixed profiles after the fact.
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

          ardia = lib.mkIf (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
            enable = true;
            # The module overrides commandLineArgs, which the official flake does
            # not accept. Install it directly and use its CLI for space sync.
            package = null;
            sync.cli = lib.getExe ardiaPackage;

            # Keep each space on its own Chromium profile. Space sync prompts
            # for missing extensions once command-line control is enabled.
            spaces = {
              Personal = {
                default = true;
                extensions = heliumExtensionIds;
              };
              ecoPortal.extensions = heliumExtensionIds;
              YouTube.extensions = heliumExtensionIds ++ heliumYouTubeExtensionIds;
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
