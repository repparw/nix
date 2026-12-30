{ ... }:
{
  den.aspects.ai.provides.speech = {
    nixos =
      { config, pkgs, ... }:
      let
        defaults = "${config.services.speechd.package}/etc/speech-dispatcher";
        heart = pkgs.callPackage ../../_packages/sd-heart { };
      in
      {
        services.speechd = {
          enable = true;
          # Keep Heart as the only advertised voice while Chromium loads its voice list.
          # Speech Dispatcher still routes Spanish to its built-in eSpeak NG fallback.
          config = ''
            Include "${defaults}/speechd.conf"
            AudioOutputMethod "pipewire"
            AddModule "heart" "${heart}/libexec/sd_heart" "kokoro-heart.conf"
            DefaultModule heart
            DefaultVolume 0
            LanguageDefaultModule "en" "heart"
            LanguageDefaultModule "es" "espeak-ng-fallback"
          '';
          modules.kokoro-heart = ''
            HeartModelDir "${heart.model}"
            HeartPreload af_heart
            TextNormalization 0
          '';
        };

        # Setting speechd.config replaces the package's entire configuration directory.
        environment.etc."speech-dispatcher/clients".source = "${defaults}/clients";
        environment.etc."speech-dispatcher/modules".source = "${defaults}/modules/*.conf";
      };
  };
}
