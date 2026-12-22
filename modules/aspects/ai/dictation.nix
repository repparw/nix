{ inputs, ... }:
let
  pythonFor =
    pkgs:
    pkgs.python3.withPackages (ps: [
      ps.aiohttp
      ps.mcp
    ]);
in
{
  flake-file.inputs.anomaly-hex = {
    url = "github:anomalyco/hex";
    inputs.nixpkgs.follows = "nixpkgs";
    inputs.home-manager.follows = "home-manager";
  };

  den.aspects.ai.provides.dictation = {
    provides.to-hosts.nixos.nixpkgs.overlays = [
      (final: _: {
        # anomalyco/hex#1401 needs a native picker hook. Keep the release and its Cargo pins.
        anomaly-hex =
          inputs.anomaly-hex.packages.${final.stdenv.hostPlatform.system}.hex.overrideAttrs
            (old: {
              patches = (old.patches or [ ]) ++ [
                ./hex-annotate/destination.patch
                # Linux search focus and scrolling (anomalyco/hex#4339 and #4340).
                ./hex-annotate/picker.patch
              ];
            });
      })
    ];

    homeManager =
      { pkgs, lib, ... }:
      let
        # Hex can already be running when a capture starts. Give every entry
        # point the same registration path, independent of the adapter lifetime.
        hex = pkgs.symlinkJoin {
          name = "hex-t3-${pkgs.anomaly-hex.version}";
          paths = [ pkgs.anomaly-hex ];
          nativeBuildInputs = [ pkgs.makeWrapper ];
          postBuild = ''
            wrapProgram "$out/bin/hex" \
              --run 'export HEX_ANNOTATE_DESTINATION="$XDG_RUNTIME_DIR/hex-annotate-t3/endpoint.json"'
            desktop="$out/share/applications/anomaly.hex.desktop"
            substitute "$desktop" "$TMPDIR/hex.desktop" --replace-fail "${pkgs.anomaly-hex}/bin/hex" "$out/bin/hex"
            mv -f "$TMPDIR/hex.desktop" "$desktop"
          '';
        };
        hexToggle = pkgs.writeShellApplication {
          name = "hex-toggle";
          runtimeInputs = [ hex ];
          text = ''
            if ! hex status >/dev/null 2>&1; then
              hex start
            fi
            hex dictation toggle
          '';
        };
        hexAnnotateToggle = pkgs.writeShellApplication {
          name = "hex-annotate-toggle";
          runtimeInputs = [
            hex
            pkgs.systemd
          ];
          text = ''
            if ! hex status >/dev/null 2>&1; then
              hex start
            fi
            # Keep recording and stopping independent of OAuth approval.
            systemctl --user start --no-block hex-annotate-t3.service || echo "T3 picker unavailable" >&2
            hex annotate toggle
          '';
        };
      in
      {
        systemd.user.services.hex-annotate-t3 = {
          Unit = {
            Description = "Hex Annotate destinations for T3 Code";
            After = [ "t3code.service" ];
            BindsTo = [ "t3code.service" ];
            PartOf = [ "graphical-session.target" ];
          };
          Service = {
            ExecStart = "${pythonFor pkgs}/bin/python ${./hex-annotate/t3.py}";
            Environment = "PATH=${
              lib.makeBinPath [
                pkgs.systemd
                pkgs.libnotify
                pkgs.firefox
              ]
            }";
            RuntimeDirectory = "hex-annotate-t3";
            RuntimeDirectoryMode = "0700";
            UMask = "0077";
          };
        };
        home.packages = [
          hex
          pkgs.wl-clipboard
          pkgs.wtype
          hexToggle
          hexAnnotateToggle
        ];
      };
  };

  perSystem = { pkgs, ... }: {
    checks.hex-annotate-t3 = pkgs.runCommand "hex-annotate-t3-tests" { } ''
      cd ${./hex-annotate}
      ${pythonFor pkgs}/bin/python -B -m unittest discover -v
      touch "$out"
    '';
  };
}
