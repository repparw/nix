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
  # Publish only expensive hermetic checks that allow substitution; main-packages
  # already handles main-only Cachix uploads and skips already-cached outputs.
  cachedChecks =
    system:
    let
      checks = inputs.self.checks.${system} or { };
      selected = lib.optional (checks ? backup-exports) checks.backup-exports;
    in
    map (
      check:
      assert check.allowSubstitutes or true;
      check
    ) selected;
  targetsFor =
    system: hosts:
    let
      hostPackages = lib.concatMap (
        name:
        let
          host = inputs.self.nixosConfigurations.${name};
        in
        packagesFor host.config host.options.services
      ) (lib.attrNames hosts);
    in
    lib.genAttrs' (hostPackages ++ selfPackages system ++ cachedChecks system) (package: {
      name = builtins.unsafeDiscardStringContext (baseNameOf package.drvPath);
      value = package;
    });
in
{
  flake.ciPackages = lib.mapAttrs targetsFor den.hosts;

  perSystem =
    { config, pkgs, ... }:
    {
      packages.cachix = pkgs.cachix;
      packages.nix-fast-build = pkgs.nix-fast-build;
      checks.ci-package-targets = import ./_tests/ci-packages.nix {
        inherit pkgs;
        cachedChecks = [ config.checks.backup-exports ];
      };
    };
}
