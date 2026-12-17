{
  inputs,
  lib,
  den,
  ...
}:
{
  perSystem =
    { config, pkgs, ... }:
    {
      checks =
        let
          hosts = lib.attrNames inputs.self.nixosConfigurations;
          fleetCli = inputs.self.nixosConfigurations.alpha.config.modules.fleet-cli.package;
          hermesPackages = import ./aspects/services/hermes/_packages.nix { inherit pkgs; };
          evalHost =
            host:
            let
              evaluatedDrvPath =
                builtins.unsafeDiscardStringContext
                  inputs.self.nixosConfigurations.${host}.config.system.build.toplevel.drvPath;
            in
            pkgs.runCommand "check-nixos-${host}-eval" { } ''
              printf '%s\n' ${lib.escapeShellArg evaluatedDrvPath} > $out
            '';
          isGeneratedShellPackage =
            package:
            lib.isDerivation package && package ? text && package ? checkPhase && package.executable or false;
          packageRecord = source: package: {
            label = "${source}:${package.meta.mainProgram or package.name}";
            script = pkgs.writeText "${package.meta.mainProgram or package.name}-generated.sh" ''
              #!${pkgs.runtimeShell}
              ${builtins.unsafeDiscardStringContext package.text}
            '';
          };
          homePackageRecords = lib.concatMap (
            host:
            lib.concatLists (
              lib.mapAttrsToList (
                user: userConfig:
                map (packageRecord "home:${host}:${user}") (
                  lib.filter isGeneratedShellPackage (lib.flatten (userConfig.home.packages or [ ]))
                )
              ) (inputs.self.nixosConfigurations.${host}.config.home-manager.users or { })
            )
          ) hosts;
          flakePackageRecords = lib.mapAttrsToList (name: package: packageRecord "flake:${name}" package) (
            lib.filterAttrs (_: isGeneratedShellPackage) config.packages
          );
          generatedShellRecords = homePackageRecords ++ flakePackageRecords;
          generatedShellsByScript = lib.foldl' (
            scripts: record:
            let
              key = builtins.unsafeDiscardStringContext record.script;
              previous =
                scripts.${key} or {
                  inherit (record) script;
                  labels = [ ];
                };
            in
            scripts
            // {
              ${key} = previous // {
                labels = previous.labels ++ [ record.label ];
              };
            }
          ) { } generatedShellRecords;
          generatedShellChecks = lib.concatStringsSep "\n" (
            lib.mapAttrsToList (
              _: entry:
              let
                description = lib.concatStringsSep ", " (lib.sort builtins.lessThan (lib.unique entry.labels));
              in
              ''
                printf 'ShellCheck generated application: %s\n' ${lib.escapeShellArg description}
                if ! shellcheck ${lib.escapeShellArg entry.script}; then
                  printf 'ShellCheck failed for generated application: %s (%s)\n' \
                    ${lib.escapeShellArg description} ${lib.escapeShellArg entry.script} >&2
                  exit 1
                fi
              ''
            ) generatedShellsByScript
          );
        in
        {
          hermes-crash-triage = hermesPackages.crash.check;
          hermes-package-triage = hermesPackages.package.check;
          grafana-alert-triage = hermesPackages.alert.check;
          bna-bills = (import ./aspects/services/bna-bills/_package.nix { inherit pkgs; }).check;
          lan-presence = pkgs.runCommand "check-lan-presence" { nativeBuildInputs = [ pkgs.python3 ]; } ''
            python3 -B -m unittest discover -s ${./_services/lan-presence} -v
            touch "$out"
          '';
          lan-presence-vm = import ./_tests/lan-presence-vm.nix { inherit pkgs; };
          coredump-collector =
            pkgs.runCommand "check-coredump-collector" { nativeBuildInputs = [ pkgs.python3 ]; }
              ''
                cp -r ${./aspects/services/coredump-watch} source
                chmod -R u+w source
                python3 -m unittest discover -s source -v
                touch $out
              '';

          btrfs-health =
            let
              script = pkgs.writeText "btrfs-health-root.sh" inputs.self.nixosConfigurations.alpha.config.systemd.services.btrfs-health-root.script;
            in
            pkgs.runCommand "check-btrfs-health"
              {
                nativeBuildInputs = with pkgs; [
                  nodejs
                  bash
                  coreutils
                  gawk
                  gnugrep
                  shellcheck
                ];
              }
              ''
                shellcheck --shell=bash ${script}
                node ${./_tests/btrfs-health.mjs} ${script}
                touch $out
              '';

          monitoring-fleet = import ./_tests/monitoring-fleet.nix { inherit inputs lib pkgs; };

          host-persistence = import ./_tests/host-persistence.nix { inherit inputs lib pkgs; };
          host-persistence-vm = import ./_tests/host-persistence-vm.nix { inherit inputs pkgs; };

          # Every host must see the same topology, including machines that
          # publish no services and LAN addresses only where configured.
          service-host-inventory =
            let
              hosts = lib.concatMapAttrs (_system: machines: machines) den.hosts;
              hostNames = lib.attrNames inputs.self.nixosConfigurations;
              expectedAddresses = lib.mapAttrs (_: host: host.serviceAddress) hosts;
              expectedLanAddresses = lib.mapAttrs (_: host: host.lanAddress) (
                lib.filterAttrs (_: host: host ? lanAddress) hosts
              );
              inventories = map (name: inputs.self.nixosConfigurations.${name}.config.modules.services) hostNames;
            in
            assert lib.attrNames hosts == hostNames;
            assert lib.all (
              inventory:
              inventory.hostAddresses == expectedAddresses && inventory.hostLanAddresses == expectedLanAddresses
            ) inventories;
            pkgs.writeText "service-host-inventory.json" (
              builtins.toJSON {
                inherit expectedAddresses expectedLanAddresses;
              }
            );

          fleet-failed-units =
            let
              expectedJobs = {
                alpha = [
                  "restic-backups-offsite"
                  "btrfs-health-root"
                  "btrfs-scrub@"
                  "jellyfin-backup"
                ];
                pi = [ "restic-backups-offsite" ];
                epsilon = [ "restic-backups-offsite" ];
              };
              retainedJobsHaveHooks = lib.all (
                host:
                lib.all (
                  job:
                  lib.hasInfix "/fleet-unit-record %n"
                    inputs.self.nixosConfigurations.${host}.config.systemd.units."${job}.service".text
                ) expectedJobs.${host}
              ) (lib.attrNames expectedJobs);
              collectorsAreInstalled = lib.all (
                host:
                let
                  config = inputs.self.nixosConfigurations.${host}.config;
                in
                lib.elem config.modules.fleet-unit-state.snapshot config.environment.systemPackages
              ) (lib.attrNames expectedJobs);
              probe = pkgs.writeText "fleet-health-probe-test.sh" (
                builtins.unsafeDiscardStringContext inputs.self.nixosConfigurations.pi.config.modules.fleet-health.probe.text
              );
            in
            assert retainedJobsHaveHooks;
            assert collectorsAreInstalled;
            pkgs.runCommand "check-fleet-failed-units"
              {
                nativeBuildInputs = with pkgs; [
                  nodejs
                  bash
                  coreutils
                  findutils
                  gawk
                  gnugrep
                  util-linux
                ];
                FLEET_HEALTH_PROBE = probe;
                FLEET_UNIT_SOURCE = ./aspects/fleet-unit-state;
                TEST_BASH = "${pkgs.bash}/bin/bash";
              }
              ''
                ${pkgs.shellcheck}/bin/shellcheck -s bash ${probe}
                node --test ${./_tests/fleet-failed-units.mjs}
                touch $out
              '';

          free-model-watch =
            pkgs.runCommand "check-free-model-watch"
              {
                LOCALE_ARCHIVE = "${pkgs.glibcLocales}/lib/locale/locale-archive";
                nativeBuildInputs = with pkgs; [
                  python3
                  bash
                  coreutils
                  jq
                  gnused
                  gnugrep
                ];
              }
              ''
                python ${./_tests/free-model-watch.py} ${inputs.self.nixosConfigurations.alpha.config.modules.free-model-watch.script}/bin/free-model-watch
                touch $out
              '';

          curl-auth-header =
            let
              fixtureDir = "/tmp/curl-auth-header-test";
              fakeCurl = pkgs.writeShellScriptBin "curl" ''
                set -euo pipefail
                ${pkgs.coreutils}/bin/tr '\0' '\n' < "/proc/$$/cmdline" > "$STUB_DIR/cmdline"
                ${pkgs.coreutils}/bin/cat > "$STUB_DIR/header"
                case "$STUB_MODE" in
                  discord-post) printf '{"id":"msg-123"}\n200' ;;
                  discord-delete) printf '204' ;;
                  jellyfin-backup) printf '{"Path":"/var/lib/jellyfin/data/backups/jellyfin-backup-20260101.zip"}\n' ;;
                  *) echo "unexpected STUB_MODE: $STUB_MODE" >&2; exit 1 ;;
                esac
              '';
              stubPkgs = pkgs // {
                curl = fakeCurl;
              };
              testServicesLib = import ./_services/lib.nix {
                inherit lib;
                pkgs = stubPkgs;
                discordEnvFile = "${fixtureDir}/hermes-env";
              };
              discordNotify = testServicesLib.mkDiscordNotify stubPkgs "test-channel";
              jellyfinAspect = import ./aspects/services/jellyfin.nix { inherit den lib; };
              jellyfinModule = jellyfinAspect.den.aspects.nixos-services.provides.jellyfin.nixos {
                pkgs = stubPkgs;
                options = { };
                config = {
                  sops.secrets.jellyfinBackupKey.path = "${fixtureDir}/jellyfin-key";
                  containers = { };
                  modules.services = {
                    hostName = "test";
                    definitions.jellyfin = {
                      host = "test";
                      port = 8096;
                      backup.path = "${fixtureDir}/jellyfin-backups";
                    };
                  };
                };
              };
              jellyfinJob = builtins.elemAt jellyfinModule.config.contents 1;
              jellyfinService = jellyfinJob.systemd.services.jellyfin-backup.serviceConfig;
              jellyfinBackup = jellyfinService.ExecStart;
            in
            pkgs.runCommand "check-curl-auth-header"
              {
                nativeBuildInputs = with pkgs; [
                  coreutils
                  gnugrep
                ];
              }
              ''
                rm -rf ${fixtureDir}
                mkdir -p ${fixtureDir}/jellyfin-backups
                export STUB_DIR=${fixtureDir}

                assert_request() {
                  local marker="$1" expected_header="$2"
                  if grep -qF -- "$marker" "$STUB_DIR/cmdline"; then
                    echo "secret marker leaked into curl argv" >&2
                    exit 1
                  fi
                  grep -qxF -- "--header" "$STUB_DIR/cmdline"
                  grep -qxF -- "@-" "$STUB_DIR/cmdline"
                  test "$(cat "$STUB_DIR/header")" = "$expected_header"
                  rm -f "$STUB_DIR/cmdline" "$STUB_DIR/header"
                }

                discord_marker='INERT_DISCORD_TOKEN_"BACKSLASH\123'
                jellyfin_marker='INERT_JELLYFIN_KEY_"BACKSLASH\456'

                printf "DISCORD_BOT_TOKEN='%s'\r\n" "$discord_marker" > ${fixtureDir}/hermes-env

                mid=$(STUB_MODE=discord-post ${discordNotify}/bin/discord-notify post "hello")
                test "$mid" = "msg-123"
                assert_request "$discord_marker" "Authorization: Bot $discord_marker"

                STUB_MODE=discord-delete ${discordNotify}/bin/discord-notify delete "msg-123"
                assert_request "$discord_marker" "Authorization: Bot $discord_marker"

                printf '%s\r\n' "$jellyfin_marker" > ${fixtureDir}/jellyfin-key
                printf 'zip-bytes' > ${fixtureDir}/jellyfin-backups/jellyfin-backup-20260101.zip
                STUB_MODE=jellyfin-backup ${jellyfinBackup} >/dev/null
                assert_request "$jellyfin_marker" \
                  "Authorization: MediaBrowser Client=Backup, Device=JellyfinBackup, DeviceId=jellyfin-backup, Version=1, Token=$jellyfin_marker"

                printf 'DISCORD_BOT_TOKEN=%s\n' $'\r' > ${fixtureDir}/hermes-env
                if STUB_MODE=discord-post ${discordNotify}/bin/discord-notify post "bad" 2>/dev/null; then
                  echo "expected discord-notify to reject empty/CR-only token" >&2
                  exit 1
                fi
                printf 'DISCORD_BOT_TOKEN=%s\n' $'"line1\nline2"' > ${fixtureDir}/hermes-env
                if STUB_MODE=discord-post ${discordNotify}/bin/discord-notify post "bad" 2>/dev/null; then
                  echo "expected discord-notify to reject embedded newline" >&2
                  exit 1
                fi

                printf '\r\n' > ${fixtureDir}/jellyfin-key
                if STUB_MODE=jellyfin-backup ${jellyfinBackup} 2>/dev/null; then
                  echo "expected jellyfin-create-backup to reject empty/CR-only key" >&2
                  exit 1
                fi
                printf 'line1\nline2\n' > ${fixtureDir}/jellyfin-key
                if STUB_MODE=jellyfin-backup ${jellyfinBackup} 2>/dev/null; then
                  echo "expected jellyfin-create-backup to reject embedded newline" >&2
                  exit 1
                fi

                touch $out
              '';

          ci-workflow =
            pkgs.runCommand "check-ci-workflow"
              {
                nativeBuildInputs = [ pkgs.actionlint ];
              }
              ''
                cd ${inputs.self}
                actionlint -shellcheck= .github/workflows/*.yml
                touch $out
              '';

          formatting =
            pkgs.runCommand "check-formatting"
              {
                nativeBuildInputs = [ config.formatter ];
              }
              ''
                export HOME=$(mktemp -d)
                cp -r ${inputs.self} src
                chmod -R +w src
                cd src
                treefmt --tree-root . --walk filesystem --fail-on-change || {
                  ${pkgs.diffutils}/bin/diff -ru ${inputs.self} . | head -n 300 || true
                  exit 1
                }
                touch $out
              '';

          generated-shellcheck =
            pkgs.runCommand "check-generated-shellcheck"
              {
                nativeBuildInputs = [ pkgs.shellcheck ];
              }
              ''
                ${generatedShellChecks}
                touch $out
              '';

          home-state-backup =
            let
              prepareHomeState = import ./_scripts/prepare-home-state.nix { inherit pkgs lib; };
              fakeRestic = pkgs.writeShellScriptBin "restic" ''
                for arg in "$@"; do
                  if [ "$arg" = backup ]; then
                    touch "$RESTIC_FAKE_STARTED"
                    while [ ! -e "$RESTIC_FAKE_RELEASE" ]; do
                      ${pkgs.coreutils}/bin/sleep 0.1
                    done
                    break
                  fi
                done
              '';
              lockedRestic = import ./_scripts/stage-locked-restic.nix { inherit pkgs lib; } {
                lockFile = "/tmp/home-state-fixture-root/.stage.lock";
                restic = fakeRestic;
              };
              staging = prepareHomeState {
                home = "/tmp/home-state-fixture-home";
                stateRoot = "/tmp/home-state-fixture-root";
                persistentStateDir = "/tmp/home-state-fixture-persistent";
                paths = [
                  ".config/discord/settings.json"
                  ".config/net.imput.helium/Default/Bookmarks"
                  ".local/share/opencode/"
                  "Projects/nix/infra/terraform.tfstate"
                ];
                excludes = [
                  "/.local/share/opencode/log/"
                  "/.local/share/opencode/tool-output/"
                ];
                criticalPaths = [ "Projects/nix/infra/terraform.tfstate" ];
              };
              # Inspect the evaluated production selection without depending
              # on the entire Alpha host closure.
              alpha = inputs.self.nixosConfigurations.alpha.config;
              alphaHomeState = map builtins.unsafeDiscardStringContext alpha.modules.backup.homeState;
              alphaHomeStateExcludes = map builtins.unsafeDiscardStringContext alpha.modules.backup.homeStateExcludes;
              rsyncJobs = builtins.attrNames alpha.services.rsync.jobs;
              resticPaths = map builtins.unsafeDiscardStringContext alpha.services.restic.backups.offsite.paths;
              offsiteExcludes = map builtins.unsafeDiscardStringContext alpha.services.restic.backups.offsite.exclude;
              claroExcludes = map builtins.unsafeDiscardStringContext alpha.services.restic.backups.claro.exclude;
              offsiteArgs = map builtins.unsafeDiscardStringContext alpha.services.restic.backups.offsite.extraBackupArgs;
              claroArgs = map builtins.unsafeDiscardStringContext alpha.services.restic.backups.claro.extraBackupArgs;
            in
            pkgs.runCommand "check-home-state-backup"
              {
                nativeBuildInputs = [
                  pkgs.coreutils
                  pkgs.jq
                  pkgs.util-linux
                  pkgs.python3
                  pkgs.sqlite
                ];
              }
              ''
                                home=/tmp/home-state-fixture-home
                                state_root=/tmp/home-state-fixture-root
                                rm -rf /tmp/home-state-fixture-*
                                mkdir -p "$home/.config/discord" \
                                  "$home/.config/net.imput.helium/Default" \
                                  "$home/.local/share/opencode/log" \
                                  "$home/Projects/nix/infra" "$state_root"
                                printf '{}' > "$home/.config/discord/settings.json"
                                printf '{"roots":{}}\n' > "$home/.config/net.imput.helium/Default/Bookmarks"
                                printf '{"version":4,"serial":1,"resources":[]}\n' > "$home/Projects/nix/infra/terraform.tfstate"
                                printf 'log' > "$home/.local/share/opencode/log/current.log"
                                printf 'secret' > "$home/.local/share/opencode/auth.json"
                                sqlite3 "$home/.local/share/opencode/opencode.db" \
                                  "CREATE TABLE session(value TEXT); INSERT INTO session VALUES('saved');"
                                sqlite3 "$home/.config/net.imput.helium/Default/DIPS" 'CREATE TABLE test(x)'

                                home_state='${builtins.toJSON alphaHomeState}'
                                printf '%s' "$home_state" | jq -e '
                                  index(".config/net.imput.helium/") == null and
                                  index(".config/net.imput.helium/Default/Bookmarks") != null and
                                  index(".config/net.imput.helium/Default/Preferences") != null and
                                  index(".config/net.imput.helium/Default/Sessions/") != null and
                                  index(".config/net.imput.helium/Local State") != null and
                                  index("Projects/nix/infra/terraform.tfstate") != null and
                                  index("Projects/work/ecoportal/") != null
                                ' >/dev/null
                                home_state_excludes='${builtins.toJSON alphaHomeStateExcludes}'
                                printf '%s' "$home_state_excludes" | jq -e '
                                  index("/Projects/work/ecoportal/sandbox/tickets/") != null
                                ' >/dev/null
                                for excludes in '${builtins.toJSON offsiteExcludes}' '${builtins.toJSON claroExcludes}'; do
                                  printf '%s' "$excludes" | jq -e '
                                    index("/home/repparw/Projects/work/*/sandbox/tickets/**") != null and
                                    index("/home/repparw/Projects/work/**/*.raw.*") != null and
                                    index("/home/repparw/Projects/work/**/*vault*.json") != null
                                  ' >/dev/null
                                done
                                jobs='${builtins.toJSON rsyncJobs}'
                                printf '%s' "$jobs" | jq -e '(index("bupstate") == null) and (index("buptohdd") == null)' >/dev/null
                                paths='${builtins.toJSON resticPaths}'
                                printf '%s' "$paths" | jq -e 'index("/run/home-state-backup/offsite")' >/dev/null
                                for args in '${builtins.toJSON offsiteArgs}' '${builtins.toJSON claroArgs}'; do
                                  printf '%s' "$args" | jq -e \
                                    'index("--files-from-raw=/run/home-state-backup/offsite/.home-files") != null and index("--exclude-file=/run/home-state-backup/offsite/.home-excludes") != null' >/dev/null
                                done

                                ${staging}
                                staged="$state_root/offsite"
                                test -f "$staged/.export-complete"
                                jq -e '.status == "complete"' "$staged/.export-status.json" >/dev/null
                                test ! -e "$staged/.config/discord/settings.json"
                                test ! -e "$staged/Projects/nix/infra/terraform.tfstate"
                                test ! -e "$staged/.config/net.imput.helium/Default/Bookmarks"
                                test ! -e "$staged/.config/net.imput.helium/Default/DIPS"
                                test ! -e "$staged/.local/share/opencode/log"
                                test "$(sqlite3 "$staged/.local/share/opencode/opencode.db" \
                                  'SELECT value FROM session')" = saved

                                python3 - "$home" "$staged/.home-files" "$staged/.home-excludes" <<'PY'
                import os
                from pathlib import Path
                import sys
                home = Path(sys.argv[1])
                paths = set(Path(os.fsdecode(part)) for part in
                            Path(sys.argv[2]).read_bytes().split(b"\0") if part)
                expected = {
                    home / ".config/discord/settings.json",
                    home / ".config/net.imput.helium/Default/Bookmarks",
                    home / "Projects/nix/infra/terraform.tfstate",
                    home / ".local/share/opencode",
                }
                assert paths == expected, (paths, expected)
                excludes = set(Path(sys.argv[3]).read_text().splitlines())
                for required in (
                    str(home / ".local/share/opencode/log"),
                    str(home / ".local/share/opencode/tool-output"),
                    str(home / ".local/share/opencode/opencode.db"),
                    str(home / ".local/share/opencode/opencode.db-wal"),
                ):
                    assert required in excludes, (required, excludes)
                PY

                                export RESTIC_FAKE_STARTED="$state_root/restic-started"
                                export RESTIC_FAKE_RELEASE="$state_root/restic-release"
                                ${lib.getExe lockedRestic} -o rclone.connections=2 backup fixture &
                                restic_pid=$!
                                for attempt in $(seq 1 100); do
                                  test -f "$RESTIC_FAKE_STARTED" && break
                                  sleep 0.1
                                done
                                test -f "$RESTIC_FAKE_STARTED"
                                if flock -x -n "$state_root/.stage.lock" true; then
                                  echo 'Restic did not retain the SQLite export lock' >&2
                                  exit 1
                                fi
                                touch "$RESTIC_FAKE_RELEASE"
                                wait "$restic_pid"
                                flock -x -n "$state_root/.stage.lock" true

                                PYTHONDONTWRITEBYTECODE=1 python3 ${./_tests/home-state-sqlite.test.py} ${./scripts/home-state-sqlite.py}
                                touch $out
              '';

          tofu =
            let
              readLockedVersion =
                lockPath: provider:
                let
                  lockFile = builtins.readFile lockPath;
                  marker = "provider \"registry.opentofu.org/${provider}\" {";
                  parts = lib.splitString marker lockFile;
                  block = builtins.head (lib.splitString "}" (lib.last parts));
                  versions = builtins.filter (v: v != null) (
                    map (builtins.match "[[:space:]]*version[[:space:]]*=[[:space:]]*\"([^\"]+)\"[[:space:]]*") (
                      lib.splitString "\n" block
                    )
                  );
                in
                if parts == [ lockFile ] then
                  throw "checks.tofu: ${toString lockPath} has no ${provider} provider block"
                else if versions == [ ] then
                  throw "checks.tofu: the ${provider} provider block in ${toString lockPath} has no version"
                else
                  builtins.head (builtins.head versions);
              ociLock = ../infra/.terraform.lock.hcl;
              cfLock = ../infra/cloudflare/.terraform.lock.hcl;
              ociVersion = readLockedVersion ociLock "oracle/oci";
              ociProvider = pkgs.fetchurl {
                url = "https://github.com/oracle/terraform-provider-oci/releases/download/v${ociVersion}/terraform-provider-oci_${ociVersion}_linux_amd64.zip";
                sha256 = "3e3017f035fac18114e0b1d29c72430958054def0f800c22d36e1144d0c76422";
              };
              cloudflareVersion = readLockedVersion cfLock "cloudflare/cloudflare";
              cloudflareProvider = pkgs.fetchurl {
                url = "https://github.com/cloudflare/terraform-provider-cloudflare/releases/download/v${cloudflareVersion}/terraform-provider-cloudflare_${cloudflareVersion}_linux_amd64.zip";
                sha256 = "800cf3c99cb3a40132eb73295cea67b99b8133162e464de58775332854b41a41";
              };
            in
            pkgs.runCommand "check-tofu"
              {
                nativeBuildInputs = [
                  pkgs.opentofu
                  pkgs.unzip
                ];
              }
              ''
                export HOME=$TMPDIR
                export TF_IN_AUTOMATION=1

                # OpenTofu's filesystem mirror expects provider binaries at
                # <dir>/<host>/<namespace>/<type>/<version>/<os>_<arch>/.
                oci_dir=$TMPDIR/plugins/registry.opentofu.org/oracle/oci/${ociVersion}/linux_amd64
                cf_dir=$TMPDIR/plugins/registry.opentofu.org/cloudflare/cloudflare/${cloudflareVersion}/linux_amd64
                mkdir -p "$oci_dir" "$cf_dir"
                unzip -q -j ${ociProvider} -d "$oci_dir"
                unzip -q -j ${cloudflareProvider} -d "$cf_dir"

                cat > "$TMPDIR/tofu.rc" <<EOF
                provider_installation {
                  filesystem_mirror {
                    path    = "$TMPDIR/plugins"
                    include = ["registry.opentofu.org/*/*"]
                  }
                }
                EOF
                export TF_CLI_CONFIG_FILE="$TMPDIR/tofu.rc"

                cp -r ${inputs.self}/infra module
                chmod -R u+w module
                cd module
                mkdir -p .terraform
                tofu init -backend=false -input=false
                tofu fmt -check -recursive .
                tofu validate .

                cd cloudflare
                mkdir -p .terraform
                export TF_VAR_state_encryption_passphrase="disposable-ci-validation-passphrase"
                tofu init -backend=false -input=false
                tofu validate .
                tofu test
                touch $out
              '';

          automations =
            pkgs.runCommand "check-automations"
              {
                nativeBuildInputs = [
                  (pkgs.python3.withPackages (ps: [ ps.lxml ]))
                  (import ./aspects/services/automations/_package.nix { inherit pkgs; })
                ];
              }
              ''
                export PYTHONDONTWRITEBYTECODE=1
                python3 ${./aspects/services/automations}/test_extractors.py
                python3 ${./aspects/services/automations}/test_urlwatch.py
                touch $out
              '';

          agent-docs =
            pkgs.runCommand "check-agent-docs"
              {
                nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.pyyaml ])) ];
              }
              ''
                export PYTHONDONTWRITEBYTECODE=1
                python3 ${./scripts}/check-agent-docs.test.py ${inputs.self}
                touch $out
              '';

          fleet-cli =
            pkgs.runCommand "check-fleet-cli"
              {
                nativeBuildInputs = [
                  fleetCli
                  pkgs.jq
                  pkgs.python3
                  pkgs.bash
                  pkgs.git
                  pkgs.util-linux
                  pkgs.shellcheck
                ];
              }
              ''
                fleet --help >/dev/null
                fleet health --help >/dev/null
                fleet backup --help >/dev/null

                registry=$(fleet commands --json)
                printf '%s\n' "$registry" | jq -e 'type == "array" and length > 0' >/dev/null

                while IFS= read -r row; do
                  usage=$(printf '%s' "$row" | jq -r .usage)
                  mapfile -t path < <(printf '%s' "$row" | jq -r '.path[]')
                  help=$(fleet "''${path[@]}" --help)
                  grep -F "Usage: $usage" <<< "$help" >/dev/null
                done < <(printf '%s\n' "$registry" | jq -c '.[]')

                if fleet commands nope >/dev/null 2>&1; then
                  echo "fleet commands accepted an invalid argument" >&2
                  exit 1
                fi
                if fleet backup status nope >/dev/null 2>&1; then
                  echo "fleet backup status accepted an invalid argument" >&2
                  exit 1
                fi
                if fleet debug not-a-host >/dev/null 2>&1; then
                  echo "fleet debug accepted an unknown host" >&2
                  exit 1
                fi

                python3 ${./scripts/fleet-readiness.test.py} ${./scripts/fleet-readiness-probe.sh} ${./scripts/fleet-readiness-deliver.sh}
                python3 ${./scripts/fleet-reboot-required.test.py} ${./scripts/fleet-reboot-required.sh}
                python3 ${./scripts/pi-generation-retention.test.py} ${./scripts/pi-generation-retention.py}
                touch $out
              '';

          service-definitions =
            let
              alpha = inputs.self.nixosConfigurations.alpha.config;
              pi = inputs.self.nixosConfigurations.pi.config;
              epsilon = inputs.self.nixosConfigurations.epsilon.config;
              domain = alpha.modules.services.domain;
              definitions = alpha.modules.services.definitions // epsilon.modules.services.definitions;
              registryNames = config: lib.attrNames config.modules.services.definitions;
              fleetRegistryMatches =
                registryNames alpha == registryNames pi && registryNames alpha == registryNames epsilon;

              evalDefinition =
                definition:
                builtins.tryEval (
                  (lib.evalModules {
                    modules = [
                      ./_services/service-definitions.nix
                      { modules.services.definitions.invalid = definition; }
                    ];
                  }).config.modules.services.definitions.invalid
                );
              invalidDefinitions = map evalDefinition [
                {
                  hostname = "routed";
                }
                {
                  monitor = true;
                  port = 8080;
                }
                {
                  hostname = "monitored";
                  monitor = true;
                }
                {
                  hostname = "";
                  port = 8080;
                }
                {
                  hostname = "invalid.example";
                  port = 8080;
                }
                {
                  healthcheck = "/healthcheck";
                }
              ];
              duplicateHostnames = builtins.tryEval (
                (lib.evalModules {
                  modules = [
                    ./_services/service-definitions.nix
                    {
                      modules.services.definitions = {
                        first = {
                          hostname = "same";
                          port = 8080;
                        };
                        second = {
                          hostname = "same";
                          port = 8081;
                        };
                      };
                    }
                  ];
                }).config.modules.services.definitions
              );

              mkIngressPolicy = import ./_services/ingress-policy.nix { inherit lib; };
              matrixPolicy = mkIngressPolicy {
                domain = "example.test";
                serviceUrl = name: "http://${name}";
                definitions = {
                  bypass = {
                    hostname = "bypass";
                    port = 1000;
                    auth = "bypass";
                  };
                  one = {
                    hostname = "one";
                    port = 1001;
                    auth = "one_factor";
                  };
                  two = {
                    hostname = "two";
                    port = 1002;
                    auth = "two_factor";
                  };
                };
              };
              unsupportedExternal = builtins.tryEval (
                (mkIngressPolicy {
                  domain = "example.test";
                  serviceUrl = name: "http://${name}";
                  definitions.unsupported = {
                    hostname = "unsupported";
                    port = 1003;
                    auth = "external";
                  };
                }).traefik
              );
              sparsePolicy = mkIngressPolicy {
                domain = "example.test";
                serviceUrl = name: "http://${name}";
                definitions.paperless = {
                  hostname = null;
                  port = null;
                  auth = "bypass";
                };
              };

              epsilonPolicy = mkIngressPolicy {
                inherit definitions domain;
                serviceUrl = name: "http://${name}";
              };
              healthcheckBypassMatches = lib.all (
                name:
                let
                  service = definitions.${name};
                in
                service.healthcheck == null
                || service.auth == "bypass"
                || service.hostname == null
                || builtins.elem service.healthcheck epsilonPolicy.tunnel.services.${name}.bypass_paths
              ) (lib.attrNames definitions);

              validationMatches =
                builtins.all (result: !result.success) invalidDefinitions && !duplicateHostnames.success;

              rss = epsilon.services.traefik.dynamicConfigOptions.http;
              rssConfig = epsilon.containers.miniflux.config.services.miniflux.config;
              rssIdentityMatches =
                rss.routers.miniflux.entryPoints == [ "tunnel" ]
                && lib.hasInfix "Header(`Cf-Access-Authenticated-User-Email`, `ubritos@gmail.com`)" rss.routers.miniflux.rule
                && rss.routers.miniflux.middlewares == [ "miniflux-user" ]
                &&
                  rss.middlewares.miniflux-user.headers.customRequestHeaders.${rssConfig.AUTH_PROXY_HEADER}
                  == "repparw"
                &&
                  rss.middlewares.strip-access-headers.headers.customRequestHeaders.${rssConfig.AUTH_PROXY_HEADER}
                  == ""
                && rss.routers.miniflux-healthcheck.middlewares == [ "strip-access-headers" ]
                && rssConfig.AUTH_PROXY_USER_CREATION == 0
                && rssConfig.TRUSTED_REVERSE_PROXY_NETWORKS == "${epsilon.containers.miniflux.hostAddress}/32";
              ingressPolicyMatches =
                rssIdentityMatches
                && !(matrixPolicy.traefik.routers.bypass ? middlewares)
                &&
                  lib.all
                    (
                      router:
                      !(router ? middlewares)
                      && lib.hasInfix "Cf-Access-Jwt-Assertion" router.rule
                      && lib.hasInfix "Cf-Access-Authenticated-User-Email" router.rule
                    )
                    [
                      matrixPolicy.traefik.routers.one
                      matrixPolicy.traefik.routers.two
                    ]
                && matrixPolicy.traefik.routers.one.entryPoints == [ "tunnel" ]
                && matrixPolicy.traefik.routers.two.entryPoints == [ "tunnel" ]
                && epsilon.services.traefik.dynamicConfigOptions.http.routers.paperless.entryPoints == [ "tunnel" ]
                &&
                  epsilon.services.traefik.dynamicConfigOptions.http.routers.paperless-bypass.middlewares == [
                    "strip-access-headers"
                  ]
                &&
                  epsilon.services.traefik.dynamicConfigOptions.http.middlewares.strip-access-headers.headers.customRequestHeaders."Cf-Access-Authenticated-User-Email"
                  == ""
                && matrixPolicy.tunnel.services.bypass.auth == "bypass"
                && matrixPolicy.tunnel.services.one.auth == "one_factor"
                && matrixPolicy.tunnel.services.two.auth == "two_factor"
                && !unsupportedExternal.success
                && !(sparsePolicy.tunnel.services ? paperless)
                && !(epsilonPolicy.tunnel.services ? authelia)
                && !(epsilonPolicy.tunnel.services ? jellyfin)
                && healthcheckBypassMatches;

              remoteConnector = epsilon.systemd.services.cloudflared-tunnel-epsilon-edge-remote.serviceConfig;
              tunnelRoutingMatches =
                !(epsilon.systemd.services ? cloudflared-tunnel-epsilon-edge)
                && lib.hasInfix "--disable-path-normalization=false" remoteConnector.ExecStart
                && lib.hasInfix "--token-file %d/token" remoteConnector.ExecStart
                &&
                  lib.all
                    (
                      name:
                      let
                        routers = epsilon.services.traefik.dynamicConfigOptions.http.routers;
                        bypass = routers."${name}-bypass";
                      in
                      bypass.priority > routers.${name}.priority
                      && bypass.entryPoints == [ "tunnel" ]
                      && bypass.middlewares == [ "strip-access-headers" ]
                    )
                    [
                      "prowlarr"
                      "paperless"
                      "miniflux"
                      "wealthfolio"
                    ]
                && epsilon.services.traefik.staticConfigOptions.entryPoints.tunnel.address == "127.0.0.1:8443"
                && !epsilon.services.ddclient.enable;

              hardeningMatches =
                epsilon.services.traefik.staticConfigOptions.api.dashboard == false
                && epsilon.services.traefik.staticConfigOptions.api.debug == false
                && epsilon.containers.paperless.forwardPorts == [ ];

              expected =
                fleetRegistryMatches
                && validationMatches
                && ingressPolicyMatches
                && tunnelRoutingMatches
                && hardeningMatches;
              matcherReport = builtins.toJSON {
                r = fleetRegistryMatches;
                v = validationMatches;
                i = ingressPolicyMatches;
                t = tunnelRoutingMatches;
                h = hardeningMatches;
              };
            in
            assert expected || throw matcherReport;
            pkgs.runCommand "check-service-definitions" { } ''
              echo "service definitions: valid derivation and invalid combination verified" > $out
              echo "matchers: ${matcherReport}" >> $out
            '';
        }
        // lib.genAttrs hosts evalHost;
    };
}
