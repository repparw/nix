{ inputs, lib, ... }:
let
  sdHeart = pkgs: pkgs.callPackage ../../_packages/sd-heart { };
in
{
  den.aspects.ai.provides.speech = {
    nixos =
      { config, pkgs, ... }:
      let
        defaults = "${config.services.speechd.package}/etc/speech-dispatcher";
        heart = sdHeart pkgs;
      in
      {
        services.speechd = {
          enable = true;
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

  perSystem =
    { pkgs, system, ... }:
    {
      packages = pkgs.lib.optionalAttrs (system == "x86_64-linux") {
        sd-heart = sdHeart pkgs;
      };

      checks = pkgs.lib.optionalAttrs (system == "x86_64-linux") {
        sd-heart-ci-package =
          let
            drvPath = inputs.self.packages.x86_64-linux.sd-heart.drvPath;
            drvName = builtins.unsafeDiscardStringContext (baseNameOf drvPath);
          in
          assert lib.assertMsg (
            inputs.self.ciPackages.x86_64-linux ? ${drvName}
            && inputs.self.ciPackages.x86_64-linux.${drvName}.drvPath == drvPath
          ) "sd-heart must be included in ciPackages.x86_64-linux";
          assert lib.assertMsg (
            !(inputs.self.packages.aarch64-linux ? sd-heart)
          ) "sd-heart must not be exposed in packages.aarch64-linux";
          pkgs.runCommandLocal "check-sd-heart-ci-package" { } "touch $out";
      };
    };
}
