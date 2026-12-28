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
        # Link individual files so existing installs don't leave a second
        # discoverable skill in a hex.hm-backup directory.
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
        # Codex and Pi share .agents, also exposed to Antigravity by the skills aspect.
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

  perSystem = { pkgs, ... }: {
    checks.hex-annotate-t3 = pkgs.runCommandLocal "hex-annotate-t3-tests" { } ''
      cd ${./hex-annotate}
      ${pythonFor pkgs}/bin/python -B -m unittest discover -v
      touch "$out"
    '';
  };
}
