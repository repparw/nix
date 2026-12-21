{ den, ... }:
{
  den.aspects.ai.provides.dictation = {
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
