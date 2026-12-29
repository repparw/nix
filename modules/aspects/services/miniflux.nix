{ ... }:
let
  # Epsilon runs Miniflux without Stylix. Read the shared scheme at build time
  # because the YAML comes from a derivation.
  style = import ../_style.nix;

  mkStylixCss =
    pkgs:
    pkgs.runCommand "miniflux-stylix.css" { fontFamily = style.sansFontName; } ''
      ${pkgs.gojq}/bin/gojq -ejs --yaml-input --rawfile css ${./miniflux/stylix.css} '
        if length != 1 then error("expected one scheme") end
        | .[0].palette as $palette | $css
        | gsub("\\$(?:\\{(?<braced>[a-zA-Z_]\\w*)\\}|(?<name>[a-zA-Z_]\\w*|\\$)?)";
            (.braced // .name // error("invalid placeholder")) as $key
            | if $key == "$" then "$"
              elif $key == "fontFamily" then env.fontFamily
              else ($palette[$key] | strings | select(test("^#[0-9a-fA-F]{6}$")))
                // error("invalid palette color \($key)")
              end)
      ' ${style.schemeYamlFor pkgs} > "$out"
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
        pkgs.runCommandLocal "check-miniflux-stylix-theme"
          {
            nativeBuildInputs = [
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

            if grep -Eq '\$(base0[0-9A-Za-z]*|fontFamily)' "$css"; then
              echo "miniflux-stylix check: unexpanded template placeholder remains" >&2
              exit 1
            fi

            if grep -q -- '--body-background: #222' "$css"; then
              echo "miniflux-stylix check: stock body background remains" >&2
              exit 1
            fi

            test -x ${mkApplyStylixTheme pkgs}/bin/miniflux-apply-stylix-theme
            touch $out
          '';
    };
}
