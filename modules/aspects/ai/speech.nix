{ ... }:
{
  den.aspects.ai.provides.speech = {
    nixos =
      { config, pkgs, ... }:
      let
        defaults = "${config.services.speechd.package}/etc/speech-dispatcher";
        # The installer reads the catalogue next to its script. Keep the model,
        # attribution files and Eve, and advertise only the installed voice.
        pocket =
          pkgs.runCommand "pocket-en-eve"
            {
              nativeBuildInputs = [
                pkgs.cacert
                pkgs.jq
              ];
              outputHashMode = "recursive";
              outputHash = "sha256-5ZJvIwGUz1sGW98K/WOfLRdwPc4NvWm+gQY9mEfKsBQ=";
            }
            ''
              share=${pkgs.linux-tts}/share/speech-dispatcher-audiocpp
              cp "$share/audiocpp-models.py" .
              mkdir models
              jq '.models |= map(select(.id == "pocket-en")) |
                .models[].downloads |= map(select(.keep == true or .keep == "embeddings/eve.safetensors"))' \
                "$share/models/models.json" > models/models.json
              awk '/^\[/ { keep = $0 == "[model]" || $0 == "[voice eve]" } keep' \
                "$share/models/pocket-en.ini" > models/pocket-en.ini
              XDG_DATA_HOME="$PWD" ./audiocpp-models.py install pocket-en
              # SOURCE includes the installation timestamp.
              rm audiocpp-tts/pocket-en/SOURCE
              mkdir "$out"
              mv audiocpp-tts/pocket-en "$out/"
            '';
      in
      {
        services.speechd = {
          enable = true;
          config = ''
            Include "${defaults}/speechd.conf"
            AudioOutputMethod "pipewire"
            AddModule "audiocpp" "${pkgs.linux-tts}/lib/speech-dispatcher-modules/sd_audiocpp" "audiocpp.conf"
            DefaultModule audiocpp
            DefaultVolume 0
            LanguageDefaultModule "en" "audiocpp"
            LanguageDefaultModule "es" "espeak-ng-fallback"
          '';
          modules.audiocpp = ''
            AudiocppModelsDir "${pocket}"
            AudiocppVoice "en" "pocket-en-eve"
            AudiocppPreload pocket-en-eve
            AudiocppThreads 2
            AudiocppIdleTimeout 0
            AudiocppPrebuffer 0
          '';
        };

        # Setting speechd.config replaces the package's entire configuration directory.
        environment.etc."speech-dispatcher/clients".source = "${defaults}/clients";
        environment.etc."speech-dispatcher/modules".source = "${defaults}/modules/*.conf";
      };
  };
}
