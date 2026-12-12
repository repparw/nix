{ pkgs }:
let
  defaults = pkgs.writeText "watchers.json" (
    builtins.toJSON [
      {
        slug = "8bitdo-ultimate-2c-firmware";
        label = "8BitDo Ultimate 2C firmware";
        url = "https://support.8bitdo.com/#ultimate-2c-wireless";
        fetchUrl = "https://support.8bitdo.com/";
        mode = "extractor";
        extractor = "eightBitdoUltimate2cFirmware";
      }
      {
        slug = "nixos-latest-release-notes";
        label = "NixOS latest release notes";
        url = "https://nixos.org/manual/nixos/unstable/release-notes";
        mode = "extractor";
        extractor = "nixosReleaseChanges";
      }
      {
        slug = "cve-now-fleet-critical";
        label = "cve.now: critical and KEV vulnerabilities in fleet software";
        url = "https://cve.now/critical";
        fetchUrl = "https://cve.now/feed?filter=critical%2Ckev&format=json";
        mode = "extractor";
        extractor = "cveNowFleetVulnerabilities";
      }
    ]
  );
  config = pkgs.writeText "urlwatch.yaml" ''
    display:
      new: false
    job_defaults:
      all:
        max_tries: 3
    report:
      text:
        footer: false
      stdout:
        enabled: true
        color: false
  '';
in
pkgs.writeShellApplication {
  name = "urlwatch-automations";
  runtimeInputs = [
    pkgs.urlwatch
    (pkgs.python3.withPackages (ps: [ ps.lxml ]))
    pkgs.nodejs_24
    pkgs.curl
  ];
  text = ''
    exec python3 ${./.}/watch.py ${defaults} ${config} "$@"
  '';
}
