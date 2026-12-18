{ ... }:
{
  den.aspects.generation-retention.nixos =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.modules.generation-retention;
      retention = pkgs.writeShellApplication {
        name = "generation-retention";
        runtimeInputs = [
          config.nix.package
          pkgs.python3
        ];
        text = ''
          export GENERATION_RETENTION_KEEP="''${GENERATION_RETENTION_KEEP:-${toString cfg.keep}}"
          export GENERATION_RETENTION_ROOT_AGE="''${GENERATION_RETENTION_ROOT_AGE:-${toString cfg.rootAge}}"
          exec python3 ${../scripts/generation-retention.py} "$@"
        '';
      };
    in
    {
      options.modules.generation-retention = {
        keep = lib.mkOption {
          type = lib.types.addCheck lib.types.int (n: n >= 2);
          default = 5;
          description = "Number of recent system generations to retain (minimum 2).";
        };
        rootAge = lib.mkOption {
          type = lib.types.ints.unsigned;
          default = 14;
          description = "Sweep stale top-level gcroot symlinks older than this many days.";
        };
        dates = lib.mkOption {
          type = lib.types.str;
          default = "daily";
          description = "Systemd calendar schedule for nix-gc.service.";
        };
      };

      config = {
        environment.systemPackages = [ retention ];
        nix.gc.dates = lib.mkForce cfg.dates;
        nix.gc.options = lib.mkForce "";
        systemd.services.nix-gc.script = lib.mkForce ''
          exec ${lib.getExe retention} apply --keep ${toString cfg.keep} --root-age ${toString cfg.rootAge}
        '';
      };
    };
}
