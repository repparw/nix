{ ... }:
{
  den.aspects.ai.provides.speech = {
    nixos =
      { config, pkgs, ... }:
      let
        defaults = "${config.services.speechd.package}/etc/speech-dispatcher";
        pocket = pkgs.callPackage ../../_packages/pocket-eve.nix { };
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
