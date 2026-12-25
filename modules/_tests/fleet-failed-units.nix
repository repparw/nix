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
in
assert backupSuccessHookInstalled;
assert collectorsAreInstalled;
pkgs.runCommandLocal "check-fleet-failed-units"
  {
    nativeBuildInputs = with pkgs; [
      nodejs
      bash
      coreutils
      gawk
      gnugrep
      util-linux
    ];
    FLEET_UNIT_SOURCE = ../aspects/fleet-unit-state;
    TEST_BASH = "${pkgs.bash}/bin/bash";
  }
  ''
    node --test ${./fleet-failed-units.mjs}
    touch $out
  ''
