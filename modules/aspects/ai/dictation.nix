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
    url = "github:repparw/hex/feat/annotate-local-destination";
    inputs.nixpkgs.follows = "nixpkgs";
    inputs.home-manager.follows = "home-manager";
  };

  den.aspects.ai.provides.dictation = {
    nixos.nixpkgs.overlays = [
      (final: _: {
        anomaly-hex = inputs.anomaly-hex.packages.${final.stdenv.hostPlatform.system}.hex;
      })
    ];

    homeManager =
      { pkgs, lib, ... }:
      let
        hexSkill = {
          source = builtins.path { path = "${inputs.anomaly-hex}/skills/hex"; };
          recursive = true;
        };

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
            pkgs.jq
            pkgs.systemd
          ];
          text = ''
            if ! hex status >/dev/null 2>&1; then
              hex start
            fi
            # Keep recording and stopping independent of OAuth approval.
            systemctl --user start --no-block hex-annotate-t3.service || echo "T3 picker unavailable" >&2
            # During a capture, draw would toggle the pen instead of stopping.
            state=$(hex annotate status --json | jq -er '.state')
            case "$state" in
              idle) exec hex annotate draw ;;
              recording) exec hex annotate stop ;;
              *) echo "Unexpected Hex Annotate state" >&2; exit 1 ;;
            esac
          '';
        };
      in
      {
        home.file.".agents/skills/hex" = hexSkill;
        xdg.configFile."opencode/skills/hex" = hexSkill;
        xdg.configFile."claude/skills/hex" = hexSkill;

        systemd.user.services.hex-annotate-t3 = {
          Unit = {
            Description = "Hex Annotate destinations for T3 Code";
            After = [ "t3code.service" ];
            BindsTo = [ "t3code.service" ];
            PartOf = [ "graphical-session.target" ];
          };
          Service = {
            ExecStart = "${pythonFor pkgs}/bin/python -P ${./hex-annotate/t3.py}";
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

  perSystem = { pkgs, system, ... }: {
    # The installed binary's closure omits the vendor tree shared by source-only Hex updates.
    packages = pkgs.lib.optionalAttrs (system == "x86_64-linux") {
      hex-cargo-deps = inputs.anomaly-hex.packages.${system}.hex.cargoDeps;
    };

    checks.hex-annotate-t3 = pkgs.runCommandLocal "hex-annotate-t3-tests" { } ''
      cd ${./hex-annotate}
      ${pythonFor pkgs}/bin/python -B -m unittest discover -v
      touch "$out"
    '';
  };
}
