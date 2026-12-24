{
  inputs,
  lib,
  den,
  ...
}:
let
  packagesFor =
    config: serviceOptions:
    config.environment.systemPackages
    ++ lib.concatMap (user: user.home.packages) (lib.attrValues (config.home-manager.users or { }))
    ++
      lib.concatMap
        (
          name:
          let
            service = config.services.${name} or { };
          in
          lib.optional (
            (service.enable or false) && lib.isDerivation (service.package or null)
          ) service.package
        )
        (
          lib.attrNames (
            lib.filterAttrs (
              _: option:
              option ? enable
              && option ? package
              && (option.enable.visible or true)
              && (option.package.visible or true)
            ) serviceOptions
          )
        )
    ++ lib.filter lib.isDerivation (
      lib.concatMap (service: service.path or [ ]) (lib.attrValues (config.systemd.services or { }))
    )
    ++ lib.concatMap (container: packagesFor container.config serviceOptions) (
      lib.attrValues config.containers
    );
  hosts = [
    "alpha"
    "pi"
    "epsilon"
  ];
  hostsFor =
    system:
    map (name: inputs.self.nixosConfigurations.${name}) (
      lib.filter (name: builtins.hasAttr name den.hosts.${system}) hosts
    );
  # Auto-include custom flake packages (excluding CI helpers and host images) so
  # aspects whose services don't expose enable/package options (e.g.
  # free-games-claimer) are built and cached without manual registration.
  selfPackages =
    system:
    lib.filter lib.isDerivation (
      lib.attrValues (
        lib.removeAttrs (inputs.self.packages.${system} or { }) [
          "cachix"
          "nix-fast-build"
          "pi-sd-image"
          "vmAlpha"
        ]
      )
    );
  targetsFor =
    system:
    lib.listToAttrs (
      lib.imap0
        (index: package: {
          name = "package-${toString index}";
          value = package;
        })
        (
          (lib.concatMap (host: packagesFor host.config host.options.services) (hostsFor system))
          ++ (selfPackages system)
        )
    );
in
{
  flake.ciPackages = lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] targetsFor;

  perSystem = { pkgs, ... }: {
    packages.cachix = pkgs.cachix;
    packages.nix-fast-build = pkgs.nix-fast-build;
    checks.ci-package-targets = import ./_tests/ci-packages.nix { inherit pkgs; };
  };
}
