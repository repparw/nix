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

          run0-shim =
            let
              script =
                pkgs.writeText "sudo-run0-shim.sh"
                  inputs.self.nixosConfigurations.alpha.config.home-manager.users.repparw.home.file.".local/bin/sudo".source.text;
            in
            pkgs.runCommand "check-run0-shim" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
              shellcheck --shell=bash ${script}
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

          fleet-failed-units = import ./_tests/fleet-failed-units.nix { inherit inputs lib pkgs; };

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

          generated-shellcheck = import ./_tests/generated-shellcheck.nix {
            inherit
              config
              inputs
              lib
              pkgs
              ;
          };

          home-state-backup = import ./_tests/home-state-backup.nix { inherit inputs lib pkgs; };

          tofu = import ./_tests/tofu.nix { inherit inputs lib pkgs; };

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

          fleet-cli = import ./_tests/fleet-cli.nix { inherit inputs pkgs; };

          service-definitions = import ./_tests/service-definitions.nix { inherit inputs lib pkgs; };
        }
        // lib.genAttrs hosts evalHost;
    };
}
