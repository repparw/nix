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
          config = ''
            Include "${defaults}/speechd.conf"
            AudioOutputMethod "pipewire"
            AddModule "heart" "${heart}/libexec/sd_heart" "kokoro-heart.conf"
            AddModule "espeak-ng" "sd_espeak-ng" "espeak-ng.conf"
            DefaultModule heart
            DefaultVolume 0
            LanguageDefaultModule "en" "heart"
            LanguageDefaultModule "es" "espeak-ng"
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

    homeManager =
      { pkgs, ... }:
      {
        home.packages = [ (pkgs.callPackage ../../_packages/fono.nix { }) ];
        xdg.configFile."fono/config.toml".source = (pkgs.formats.toml { }).generate "fono.toml" {
          general.languages = [
            "en"
            "es"
          ];
          mcp.enabled = false;
        };
      };
  };
}
