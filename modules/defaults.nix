{ den, lib, ... }:
{
  den = {
    schema.user.classes = lib.mkDefault [ "homeManager" ];

    migrations.user-host-content.acknowledged = true;

    schema.host.includes = [
      den.batteries.hostname
      den.batteries.mutual-provider
      den.aspects.networking
      den.aspects.secrets
      den.aspects.persistence._.schema
      den.aspects.fleet-unit-state
      den.aspects.auto-upgrade
      den.aspects.service-host
    ];

    default = {
      includes = with den.aspects; [
        fleet-reboot
        nixpkgs
        nix
        system
      ];

      nixos.system.stateVersion = "26.05";
      nixos.systemd.targets.machines.wantedBy = [ "multi-user.target" ];
      homeManager.home.stateVersion = "26.05";

      nixos.nix.settings = {
        min-free = lib.mkDefault (3 * 1024 * 1024 * 1024);
        max-free = lib.mkDefault (6 * 1024 * 1024 * 1024);
      };
      nixos.programs.nh.clean = {
        enable = true;
        dates = lib.mkDefault "daily";
        extraArgs = lib.mkDefault "--keep 3";
      };
      nixos.boot.tmp.useTmpfs = lib.mkDefault true;
    };
  };
}
