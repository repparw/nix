{ ... }:
let
  # Stylix has no Miniflux target and Miniflux's built-in themes are embedded
  # in the binary, so the Stylix palette is applied through the per-user
  # Custom CSS (users.stylesheet) instead of a package patch: no Miniflux
  # rebuild and no API credential to provision. Epsilon runs Miniflux
  # without the style aspect, so the scheme and font name come from the
  # shared helper that modules/aspects/style.nix feeds to Stylix rather than
  # through config.lib.stylix.colors.
  style = import ../_style.nix;

  # Generated from the base16 scheme; also usable verbatim as a paste into
  # Miniflux Settings > Custom CSS. Only variables are overridden, so the
  # stock Dark - Sans Serif layout stays underneath.
  mkStylixCss =
    pkgs:
    pkgs.runCommand "miniflux-stylix.css"
      {
        nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.pyyaml ])) ];
        fontFamily = style.sansFontName;
      }
      ''
        python3 - ${style.schemeYamlFor pkgs} ${./miniflux/stylix.css} "$out" <<'PY'
        import os, re, sys, yaml
        from pathlib import Path

        keys = (
            "base00", "base01", "base02", "base03", "base04", "base05",
            "base08", "base09", "base0A", "base0B", "base0C", "base0D", "base0E", "base0F",
        )
        scheme_path, template_path, out_path = sys.argv[1:4]
        doc = yaml.safe_load(Path(scheme_path).read_text(encoding="utf-8"))
        palette = doc.get("palette") if isinstance(doc, dict) else None
        if not isinstance(palette, dict):
            palette = {}

        values = {"fontFamily": os.environ["fontFamily"]}
        for name in keys:
            value = palette.get(name)
            if not isinstance(value, str) or not re.fullmatch(r"#[0-9a-fA-F]{6}", value):
                sys.exit(f"miniflux-stylix: invalid palette color {name}: {value}")
            values[name] = value

        pattern = re.compile(r"\$(" + "|".join(values) + r")\b")
        css = pattern.sub(lambda m: values[m.group(1)], Path(template_path).read_text(encoding="utf-8"))
        Path(out_path).write_text(css, encoding="utf-8")
        PY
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
        run_psql() {
          psql --dbname='postgres:///miniflux' --quiet --tuples-only --no-align \
            --set=ON_ERROR_STOP=1 "$@"
        }

        css=$(cat ${mkStylixCss pkgs})
        for _ in {1..15}; do
          has_users=$(run_psql --command="SELECT to_regclass('public.users') IS NOT NULL;")
          if [ "$has_users" = "t" ]; then
            break
          fi
          sleep 1
        done

        result=$(
          run_psql --set=css="$css" <<'SQL'
        WITH updated AS (
          UPDATE users
          SET stylesheet = :'css'
          WHERE stylesheet IS DISTINCT FROM :'css'
          RETURNING username
        )
        SELECT
          (SELECT count(*) FROM users),
          (SELECT string_agg(username, ',') FROM updated);
        SQL
        )
        IFS='|' read -r users updated_list <<< "$result"
        if [ "$users" -eq 0 ]; then
          echo "miniflux-stylix-theme: no Miniflux users yet, skipping"
        elif [ -n "$updated_list" ]; then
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
