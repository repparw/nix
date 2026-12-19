{
  inputs,
  lib,
  pkgs,
}:
let
  hosts = [
    "alpha"
    "pi"
    "epsilon"
  ];
  backupSuccessHookInstalled = lib.all (
    host:
    lib.hasInfix "/fleet-unit-record %n"
      inputs.self.nixosConfigurations.${host}.config.systemd.units."restic-backups-offsite.service".text
  ) hosts;
  collectorsAreInstalled = lib.all (
    host:
    let
      config = inputs.self.nixosConfigurations.${host}.config;
    in
    lib.elem config.modules.fleet-unit-state.snapshot config.environment.systemPackages
  ) hosts;
  activationPrunesUntrackedUnits = lib.all (
    host:
    let
      config = inputs.self.nixosConfigurations.${host}.config;
      text = config.system.activationScripts.fleet-unit-state-prune.text;
    in
    lib.hasInfix "/fleet-unit-prune " text && lib.hasInfix "restic-backups-offsite.service" text
  ) hosts;
  probe = pkgs.writeText "fleet-health-probe-test.sh" (
    builtins.unsafeDiscardStringContext inputs.self.nixosConfigurations.pi.config.modules.fleet-health.probe.text
  );
in
assert backupSuccessHookInstalled;
assert collectorsAreInstalled;
assert activationPrunesUntrackedUnits;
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
    FLEET_UNIT_SOURCE = ../aspects/fleet-unit-state;
    TEST_BASH = "${pkgs.bash}/bin/bash";
  }
  ''
    ${pkgs.shellcheck}/bin/shellcheck -s bash ${probe} ${../aspects/fleet-unit-state/prune.sh}
    node --test ${./fleet-failed-units.mjs}
    touch $out
  ''
