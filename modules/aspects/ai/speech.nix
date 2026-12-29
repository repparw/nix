{ ... }:
let
  fonoFor = pkgs: pkgs.callPackage ../../_packages/fono.nix { };
in
{
  den.aspects.ai.provides.speech = {
    nixos = { pkgs, ... }: {
      services.speechd.enable = true;
      systemd.user.services.speech-dispatcher.path = [
        (fonoFor pkgs)
        pkgs.pipewire
      ];
    };

    homeManager =
      { config, pkgs, ... }:
      let
        # Speech Dispatcher 0.12.1 ships sd_generic but predates the Fono preset.
        upstream = pkgs.fetchurl {
          url = "https://raw.githubusercontent.com/brailcom/speechd/0f5bbf1b3be781a58e0f5c4aee317716ba9d0e15/config/modules/fono-generic.conf";
          sha256 = "fc545b8b26c9ff1b11951f32393b52f52c5ee62c85b87867c97aa5ce248c1961";
        };
        # Firefox selects by name. Advertise only the two locally provisioned voices.
        module = pkgs.runCommand "fono-generic.conf" { } ''
          sed -e '/^AddVoice /d' -e '/^DefaultVoice /d' ${upstream} > "$out"
          cat >> "$out" <<'CONF'
          GenericLanguage "es" "es" "utf-8"
          AddVoice "en" "FEMALE1" "en_US-amy-medium"
          AddVoice "es" "FEMALE1" "es_AR-daniela-high"
          DefaultVoice "en_US-amy-medium"
          CONF
        '';
        asset =
          tag: file: sha256:
          pkgs.fetchurl {
            url = "https://github.com/bogdanr/fono-voice/releases/download/${tag}/${file}";
            inherit sha256;
          };
        # Keep the cache directory writable for Fono's embedded phoneme tables.
        voices = "${config.xdg.cacheHome}/fono/models/voices";
      in
      {
        home.packages = [ (fonoFor pkgs) ];
        xdg.configFile."fono/config.toml".source = (pkgs.formats.toml { }).generate "fono.toml" {
          general.languages = [
            "en"
            "es"
          ];
          tts.backend = "local";
          tts.local.engine = "piper";
        };

        # Explicit AddModule entries disable automatic discovery of the other drivers.
        xdg.configFile."speech-dispatcher/modules/fono-generic.conf".source = module;
        xdg.configFile."speech-dispatcher/speechd.conf".text = ''
          Include "${pkgs.speechd}/etc/speech-dispatcher/speechd.conf"
          AudioOutputMethod "pipewire"
          BeginClient "*:firefox:*"
            DefaultModule fono-generic
            DefaultVoiceType "FEMALE1"
          EndClient
        '';

        home.file = {
          "${voices}/en_US-amy-medium.ort".source =
            asset "ort-1.24.2" "en_US-amy-medium.ort"
              "772c1e8621d768da23516300c85ceac55d72ec2bdd850ffa92e27124dce8036e";
          "${voices}/en_US-amy-medium.onnx.json".source =
            asset "ort-1.24.2" "en_US-amy-medium.onnx.json"
              "95a23eb4d42909d38df73bb9ac7f45f597dbfcde2d1bf9526fdeaf5466977d77";
          "${voices}/es_AR-daniela-high.ort".source =
            asset "ort-1.24.2" "es_AR-daniela-high.ort"
              "060c057e440c161e5732d64151e2646c0edc771dacda888579f70138fd5aa55a";
          "${voices}/es_AR-daniela-high.onnx.json".source =
            asset "ort-1.24.2" "es_AR-daniela-high.onnx.json"
              "aedbf69647e1d754c62ecf8e0366ca5f16af3e768e3c6b5329af6eb6bde3852b";
          "${voices}/espeak/en_dict".source =
            asset "espeak-ng-1.52" "en_dict"
              "1053f74a34af38abb6fbd64b7838dacbc655a687c48ce1bb663d364a127b05de";
          "${voices}/espeak/es_dict".source =
            asset "espeak-ng-1.52" "es_dict"
              "e7c6347e407d5c14f283eeada18b86c6d560b03b62f53659473109bbff096757";
        };
      };
  };
}
