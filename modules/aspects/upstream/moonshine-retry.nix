{ lib, ... }:
{
  # Until hgaiser/moonshine#341, fast retries can exhaust the start limit before amdgpu is ready.
  den.aspects.streaming.nixos =
    { config, ... }:
    let
      cfg = config.services.moonshine;
    in
    lib.mkIf (lib.versionOlder cfg.package.version "0.23.0") {
      systemd.services."moonshine@${cfg.user}".serviceConfig.RestartSec = 5;
    };
}
