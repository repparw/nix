{ ... }:
let
  fonoFor = pkgs: pkgs.callPackage ../../_packages/fono.nix { };
in
{
  den.aspects.ai.provides.speech = {
    nixos =
      { config, pkgs, ... }:
      let
        defaults = "${config.services.speechd.package}/etc/speech-dispatcher";
      in
      {
        services.speechd = {
          enable = true;
          config = ''
            Include "${defaults}/speechd.conf"
            AudioOutputMethod "pipewire"
            DefaultModule fono-generic
            DefaultVoiceType "FEMALE1"
          '';
          modules.fono-generic = ''
            GenericDefaultCharset "utf-8"
            GenericExecuteSynth "printf %s \'$DATA\' | fono speak stream --voice \'$VOICE\'"
            GenericCmdDependency "fono"
            GenericLanguage "en" "en" "utf-8"
            GenericLanguage "es" "es" "utf-8"
            AddVoice "en" "FEMALE1" "en_US-amy-medium"
            AddVoice "es" "FEMALE1" "es_AR-daniela-high"
            DefaultVoice "en_US-amy-medium"
          '';
        };

        # Setting speechd.config replaces the package's entire configuration directory.
        environment.etc."speech-dispatcher/clients".source = "${defaults}/clients";
        environment.etc."speech-dispatcher/modules".source = "${defaults}/modules/*.conf";
        systemd.user.services.speech-dispatcher.path = [
          (fonoFor pkgs)
          pkgs.pipewire
        ];
      };

    homeManager =
      { config, pkgs, ... }:
      let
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
          mcp.enabled = false;
          tts.backend = "local";
          tts.local.engine = "piper";
        };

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
