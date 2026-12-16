{ pkgs }:
let
  python = pkgs.python3.withPackages (ps: [ ps.lxml ]);
  urls = pkgs.writeText "urls.yaml" ''
    name: 8BitDo Ultimate 2C firmware
    url: https://support.8bitdo.com/
    user_visible_url: https://support.8bitdo.com/#ultimate-2c-wireless
    filter:
      - shellpipe: ${python}/bin/python3 ${./extract-8bitdo.py}
    ---
    name: NixOS latest release notes
    url: https://nixos.org/manual/nixos/unstable/release-notes
    filter:
      - shellpipe: ${python}/bin/python3 ${./extract-nixos-release.py}
  '';
  config = pkgs.writeText "urlwatch.yaml" ''
    display:
      new: false
    job_defaults:
      all:
        max_tries: 3
      url:
        timeout: 30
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
  passthru = { inherit urls; };
  runtimeInputs = [
    pkgs.urlwatch
    python
  ];
  text = ''
    exec python3 ${./watch.py} ${config} "$@"
  '';
}
