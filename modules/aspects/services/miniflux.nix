{ den, ... }:
let
  # Stylix has no Miniflux target and Miniflux's built-in themes are embedded
  # in the binary, so the Stylix palette is applied through the per-user
  # Custom CSS (users.stylesheet) instead of a package patch: no Miniflux
  # rebuild and no API credential to provision. Epsilon runs Miniflux
  # without the style aspect, so the scheme is read from the same yaml file
  # that modules/aspects/style.nix feeds to Stylix rather than through
  # config.lib.stylix.colors.
  schemeYamlFor = pkgs: "${pkgs.base16-schemes}/share/themes/tokyodark-terminal.yaml";

  # Generated from the base16 scheme; also usable verbatim as a paste into
  # Miniflux Settings > Custom CSS. Only variables are overridden, so the
  # stock Dark - Sans Serif layout stays underneath.
  mkStylixCss =
    pkgs:
    pkgs.runCommand "miniflux-stylix.css"
      {
        nativeBuildInputs = [
          pkgs.yq-go
          pkgs.gnugrep
        ];
      }
      ''
        scheme=${schemeYamlFor pkgs}
        for name in base00 base01 base02 base03 base04 base05 base08 base09 base0A base0B base0C base0D base0E base0F; do
          value=$(yq -r ".palette.$name" "$scheme")
          if ! printf %s "$value" | grep -Eq '^#[0-9a-fA-F]{6}$'; then
            echo "miniflux-stylix: invalid palette color $name: $value" >&2
            exit 1
          fi
          printf -v "$name" '%s' "$value"
        done

        cat > $out <<EOF
        /*
         * Miniflux Stylix theme, generated from the tokyodark-terminal
         * base16 scheme in modules/aspects/style.nix. Applied to every
         * Miniflux user by the miniflux-stylix-theme unit; the same text
         * works as a paste into Settings > Custom CSS. Select the
         * Dark - Sans Serif theme for the stock layout underneath.
         */
        :root {
            --font-family: "GoogleSansCode Nerd Font", system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, "Noto Sans", sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji";
            --entry-content-font-family: "GoogleSansCode Nerd Font", system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, "Noto Sans", sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol", "Noto Color Emoji";
            --entry-content-quote-font-family: var(--entry-content-font-family);
            --body-color: $base05;
            --body-background: $base00;
            --hr-border-color: $base02;
            --title-color: $base05;
            --link-color: $base0D;
            --link-focus-color: $base05;
            --link-hover-color: $base0C;
            --link-visited-color: $base0E;
            --header-list-border-color: $base02;
            --header-link-color: $base05;
            --header-link-focus-color: $base0D;
            --header-link-hover-color: $base0D;
            --header-active-link-color: $base0D;
            --page-header-title-color: color-mix(in srgb, $base05 75%, $base00);
            --page-header-title-border-color: $base02;
            --logo-color: $base05;
            --logo-hover-color-span: $base0D;
            --table-border-color: $base02;
            --table-th-background: $base01;
            --table-th-color: $base05;
            --table-tr-hover-background-color: $base01;
            --table-tr-hover-color: $base05;
            --button-primary-border-color: $base0D;
            --button-primary-background: $base0D;
            --button-primary-color: $base00;
            --button-primary-focus-border-color: $base0E;
            --button-primary-focus-background: $base0E;
            --input-border: 1px solid $base03;
            --input-background: $base01;
            --input-color: $base05;
            --input-placeholder-color: color-mix(in srgb, $base05 55%, $base00);
            --input-focus-color: $base05;
            --input-focus-border-color: $base0D;
            --input-focus-box-shadow: 0 0 8px color-mix(in srgb, $base0D 60%, transparent);
            --alert-color: $base0A;
            --alert-background-color: color-mix(in srgb, $base0A 12%, $base00);
            --alert-border-color: color-mix(in srgb, $base0A 45%, $base00);
            --alert-success-color: $base0B;
            --alert-success-background-color: color-mix(in srgb, $base0B 12%, $base00);
            --alert-success-border-color: color-mix(in srgb, $base0B 40%, $base00);
            --alert-error-color: $base08;
            --alert-error-background-color: color-mix(in srgb, $base08 12%, $base00);
            --alert-error-border-color: color-mix(in srgb, $base08 45%, $base00);
            --alert-info-color: $base0D;
            --alert-info-background-color: color-mix(in srgb, $base0D 12%, $base00);
            --alert-info-border-color: color-mix(in srgb, $base0D 45%, $base00);
            --panel-background: $base01;
            --panel-border-color: $base02;
            --panel-color: color-mix(in srgb, $base05 80%, $base00);
            --pagination-link-color: color-mix(in srgb, $base05 80%, $base00);
            --pagination-border-color: $base02;
            --category-color: $base05;
            --category-background-color: $base01;
            --category-border-color: $base02;
            --category-link-color: $base0A;
            --category-link-hover-color: $base09;
            --item-border-color: $base02;
            --item-padding: 4px;
            --item-title-link-font-weight: 400;
            --item-status-read-title-link-color: color-mix(in srgb, $base05 55%, $base00);
            --item-status-read-title-focus-color: color-mix(in srgb, $base0D 60%, transparent);
            --item-meta-focus-color: $base0D;
            --item-meta-li-color: color-mix(in srgb, $base05 80%, $base00);
            --current-item-border-width: 2px;
            --current-item-border-color: $base0D;
            --current-item-box-shadow: 0 0 8px color-mix(in srgb, $base0D 60%, transparent);
            --entry-header-border-color: $base02;
            --entry-header-title-link-color: $base05;
            --entry-content-color: color-mix(in srgb, $base05 85%, $base00);
            --entry-content-code-color: $base05;
            --entry-content-code-background: $base02;
            --entry-content-code-border-color: $base03;
            --entry-content-quote-color: color-mix(in srgb, $base05 70%, $base00);
            --entry-content-abbr-border-color: $base04;
            --entry-content-aside-border-color: $base03;
            --entry-enclosure-border-color: $base02;
            --parsing-error-color: $base08;
            --feed-parsing-error-background-color: color-mix(in srgb, $base0F 40%, $base00);
            --feed-parsing-error-border-style: solid;
            --feed-parsing-error-border-color: color-mix(in srgb, $base08 45%, $base00);
            --feed-has-unread-background-color: color-mix(in srgb, $base0B 14%, $base00);
            --feed-has-unread-border-style: solid;
            --feed-has-unread-border-color: color-mix(in srgb, $base0B 45%, $base00);
            --category-has-unread-background-color: color-mix(in srgb, $base0B 14%, $base00);
            --category-has-unread-border-style: solid;
            --category-has-unread-border-color: color-mix(in srgb, $base0B 45%, $base00);
            --keyboard-shortcuts-li-color: color-mix(in srgb, $base05 75%, $base00);
            --counter-color: color-mix(in srgb, $base05 65%, $base00);
            --modal-background: $base01;
            --modal-color: $base05;
            --modal-box-shadow: 0 0 8px rgba(0, 0, 0, 0.6);
        }

        html {
            color-scheme: dark;
        }

        .logo a:hover {
            color: $base0B;
        }

        .button-danger {
            border-color: $base08;
            background: color-mix(in srgb, $base08 35%, $base00);
            color: $base05;
        }

        .button-danger:focus {
            background: color-mix(in srgb, $base08 50%, $base00);
            color: $base05;
        }

        .button:disabled {
            color: color-mix(in srgb, $base05 55%, $base00);
            background: $base01;
            border-color: $base02;
        }

        .confirm {
            color: $base08;
        }
        EOF
      '';

  # Writes the generated stylesheet into users.stylesheet. Peer auth as the
  # miniflux OS/db user is the same path the backup job uses for pg_dump.
  mkApplyStylixTheme =
    pkgs:
    pkgs.writeShellApplication {
      name = "miniflux-apply-stylix-theme";
      runtimeInputs = [
        pkgs.postgresql
        pkgs.coreutils
      ];
      text = ''
        css=$(cat ${mkStylixCss pkgs})
        for _ in {1..15}; do
          has_users=$(
            psql --dbname='postgres:///miniflux' --quiet --tuples-only --no-align \
              --command="SELECT to_regclass('public.users') IS NOT NULL;"
          )
          if [ "$has_users" = "t" ]; then
            break
          fi
          sleep 1
        done
        updated=$(
          psql --dbname='postgres:///miniflux' --quiet --tuples-only --no-align \
            --set=ON_ERROR_STOP=1 --set=css="$css" <<'SQL'
        UPDATE users SET stylesheet = :'css' WHERE stylesheet IS DISTINCT FROM :'css' RETURNING username;
        SQL
        )
        users=$(
          psql --dbname='postgres:///miniflux' --quiet --tuples-only --no-align \
            --command="SELECT count(*) FROM users;"
        )
        users=''${users//[[:space:]]/}
        if [ "$users" -eq 0 ]; then
          echo "miniflux-stylix-theme: no Miniflux users yet, skipping"
        elif [ -n "$updated" ]; then
          updated_list=$(printf '%s\n' "$updated" | paste -sd, -)
          echo "miniflux-stylix-theme: applied to $updated_list"
        else
          echo "miniflux-stylix-theme: already applied"
        fi
      '';
    };
in
{
  den.aspects.nixos-services.provides.miniflux = {
    service-registry = {
      name = "miniflux";
      definition = {
        hostname = "rss";
        port = 8081;
        auth = "one_factor";
        container = true;
        monitor = true;
        healthcheck = "/healthcheck";
        backupRelativePath = "miniflux";
      };
    };

    nixos =
      {
        config,
        lib,
        options,
        pkgs,
        ...
      }:
      let
        cfg = config.modules.services;
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
        service = cfg.definitions.miniflux;
        stateDir = "${cfg.configDir}/miniflux";
        backupDir = "/srv/backups";
        createBackup = pkgs.writeShellApplication {
          name = "miniflux-create-backup";
          runtimeInputs = [
            pkgs.postgresql
            pkgs.coreutils
            pkgs.gzip
          ];
          text = ''
            set -euo pipefail
            path="${backupDir}/miniflux-backup-$(date --iso-8601=seconds).sql.gz"
            temporary=$(mktemp "${backupDir}/.miniflux-backup.XXXXXX")
            trap 'rm -f "$temporary"' EXIT
            pg_dump --dbname='postgres:///miniflux' --format=plain --no-owner \
              | gzip -9 > "$temporary"
            gzip --test "$temporary"
            mv "$temporary" "$path"
            echo "backup created: $path"
          '';
        };
        applyStylixTheme = mkApplyStylixTheme pkgs;
      in
      {
        modules = lib.optionalAttrs (options ? modules.backup.exports) {
          backup.exports.miniflux = {
            unit = "miniflux-backup.service";
            machine = "miniflux";
          };
        };

        containers.miniflux = servicesLib.mkContainer {
          inherit cfg;
          name = "miniflux";
          extraOptions.timeoutStartSec = "10min";
          bindMounts = {
            "/var/lib/postgresql" = {
              hostPath = "${stateDir}/postgresql";
              isReadOnly = false;
            };
            "/srv/backups" = {
              hostPath = stateDir;
              isReadOnly = false;
            };
          };
          serviceConfig = {
            miniflux = {
              enable = true;
              config = {
                BASE_URL = "https://${service.hostname}.${cfg.domain}";
                LISTEN_ADDR = "0.0.0.0:${toString service.port}";
                AUTH_PROXY_HEADER = "Remote-User";
                AUTH_PROXY_USER_CREATION = 0;
                TRUSTED_REVERSE_PROXY_NETWORKS = "${config.containers.miniflux.hostAddress}/32";
                CREATE_ADMIN = 0;
                CLEANUP_FREQUENCY_HOURS = 24;
                POLLING_PARSING_ERROR_LIMIT = 0;
              };
            };
          };
          extraConfig = lib.mkMerge [
            {
              # The cluster was initdb'd on the host with en_IE.UTF-8; without that
              # locale inside the container every connection fails with "database
              # locale is incompatible" and postgresql-setup grinds until timeout.
              i18n.defaultLocale = "en_IE.UTF-8";
              i18n.extraLocaleSettings.LC_MONETARY = "es_AR.UTF-8";
              i18n.supportedLocales = [
                "C.UTF-8/UTF-8"
                "en_US.UTF-8/UTF-8"
                "en_IE.UTF-8/UTF-8"
                "es_AR.UTF-8/UTF-8"
              ];
              networking.firewall.allowedTCPPorts = [ service.port ];
              systemd.services.miniflux-stylix-theme = {
                description = "Apply the Stylix-derived stylesheet to Miniflux users";
                after = [
                  "miniflux.service"
                  "postgresql.service"
                ];
                wants = [ "miniflux.service" ];
                requires = [ "postgresql.service" ];
                wantedBy = [ "multi-user.target" ];
                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  ExecStart = lib.getExe applyStylixTheme;
                  User = "miniflux";
                };
              };
            }
            (servicesLib.mkBackupJob {
              name = "miniflux";
              description = "miniflux PostgreSQL";
              inherit backupDir createBackup;
              filePattern = "miniflux-backup-*.sql.gz";
              owner = "miniflux";
              serviceConfig.User = "miniflux";
            })
          ];
        };
      };
  };

  perSystem =
    { pkgs, ... }:
    {
      checks.miniflux-stylix-theme =
        pkgs.runCommand "check-miniflux-stylix-theme"
          {
            nativeBuildInputs = [
              pkgs.yq-go
              pkgs.gnugrep
            ];
          }
          ''
            css=${mkStylixCss pkgs}
            test -s "$css"

            # Every variable upstream defines for the dark theme must be
            # overridden, so a Miniflux CSS update cannot silently leave a
            # stock color behind.
            dark=${pkgs.miniflux.src}/internal/ui/static/css/dark.css
            for var in $(grep -o -- '--[a-z0-9-]*' "$dark" | sort -u); do
              if ! grep -Eq -- "(^|[[:space:]])$var:" "$css"; then
                echo "miniflux-stylix check: missing override for $var" >&2
                exit 1
              fi
            done

            # Palette values must come through verbatim from the scheme.
            for name in base00 base01 base02 base03 base04 base05 base08 base09 base0A base0B base0C base0D base0E base0F; do
              value=$(yq -r ".palette.$name" ${schemeYamlFor pkgs})
              if ! grep -q "$value" "$css"; then
                echo "miniflux-stylix check: palette $name ($value) missing" >&2
                exit 1
              fi
            done

            if grep -q -- '--body-background: #222' "$css"; then
              echo "miniflux-stylix check: stock body background remains" >&2
              exit 1
            fi

            test -x ${mkApplyStylixTheme pkgs}/bin/miniflux-apply-stylix-theme
            touch $out
          '';
    };
}
