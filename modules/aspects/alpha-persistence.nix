{
  den,
  ...
}:
{
  den.aspects.alpha-persistence = {
    includes = [ den.aspects.persistence ];

    nixos =
      {
        config,
        lib,
        ...
      }:
      {
        assertions = [
          {
            assertion = !config.modules.persistence.enable || config.fileSystems."/".fsType == "tmpfs";
            message = "Alpha persistence requires the tmpfs-root layout in modules/hosts/alpha.nix.";
          }
        ];

        modules.persistence = {
          mutableAccounts = true;
          directories = [
            "/var/lib"
            "/var/log"
            "/git"
          ];
        };

        environment.persistence."/persist".files = lib.mkForce [ ];
      };
  };
}
