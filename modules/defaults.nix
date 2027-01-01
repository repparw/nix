{ den, lib, ... }:
{
  den = {
    schema.user.classes = lib.mkDefault [ "homeManager" ];

    # Opt in to Den v0.20's scoped user content semantics. Explicit
    # cross-scope providers below preserve intended host settings.
    migrations.user-host-content.acknowledged = true;

    schema.host.includes = [
      den.batteries.hostname
      den.batteries.mutual-provider
      den.aspects.networking
      den.aspects.secrets
      den.aspects.persistence._.schema
      den.aspects.backup._.schema
      # Every host participates in auto-upgrade, unit state, and service discovery.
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
      # Upstream moved nspawn container autoStart to machines.target; a
      # plain host never activates it, so containers silently die on the
      # first switch after the bump. Pull it into the boot chain.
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
