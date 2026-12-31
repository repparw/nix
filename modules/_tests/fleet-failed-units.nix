{
  hosts,
  lib,
  pkgs,
}:
assert lib.all (
  name:
  let
    config = hosts.${name}.config;
  in
  lib.assertMsg (
    lib.hasInfix "/fleet-unit-record %n" config.systemd.units."restic-backups-offsite.service".text
    && lib.elem config.modules.fleet-unit-state.snapshot config.environment.systemPackages
  ) "${name} must record successful offsite backups and install the unit state collector"
) (lib.attrNames hosts);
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
