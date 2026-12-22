{ inputs, ... }:
{
  flake-file.inputs.anomaly-hex = {
    url = "github:anomalyco/hex";
    inputs.nixpkgs.follows = "nixpkgs";
    inputs.home-manager.follows = "home-manager";
  };

  den.aspects.ai.provides.dictation = {
    provides.to-hosts.nixos.nixpkgs.overlays = [
      (final: _: {
        anomaly-hex = inputs.anomaly-hex.packages.${final.stdenv.hostPlatform.system}.hex;
      })
    ];

    homeManager =
      { pkgs, ... }:
      let
        hexToggle = pkgs.writeShellApplication {
          name = "hex-toggle";
          runtimeInputs = [ pkgs.anomaly-hex ];
          text = ''
            if ! hex status >/dev/null 2>&1; then
              hex start
            fi
            hex dictation toggle
          '';
        };
        hexAnnotateToggle = pkgs.writeShellApplication {
          name = "hex-annotate-toggle";
          runtimeInputs = [ pkgs.anomaly-hex ];
          text = ''
            if ! hex status >/dev/null 2>&1; then
              hex start
            fi
            hex annotate toggle
          '';
        };
      in
      {
        home.packages = [
          pkgs.anomaly-hex
          pkgs.wl-clipboard
          pkgs.wtype
          hexToggle
          hexAnnotateToggle
        ];
      };
  };
}
