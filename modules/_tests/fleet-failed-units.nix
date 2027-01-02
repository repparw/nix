{
  hosts,
  lib,
  pkgs,
}:
assert lib.all (
  name:
  let
    config = hosts.${name}.config;
    unit = config.systemd.units."restic-backups-offsite.service" or null;
  in
  lib.assertMsg (
    lib.elem config.modules.fleet-unit-state.snapshot config.environment.systemPackages
    && (
      if config.services.restic.backups ? offsite then
        lib.hasInfix "/fleet-unit-record %n" unit.text
      else
        unit == null
    )
  ) "${name} must install the collector and record offsite backups only when configured"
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
