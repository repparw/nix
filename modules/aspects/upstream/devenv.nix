{ ... }:
{
  # NixOS/nixpkgs#607650: devenv's Nix 2.35 fork needs libgit2 1.x.
  den.aspects.shell.homeManager =
    { lib, pkgs, ... }:
    {
      programs.devenv.package = lib.mkIf (pkgs.devenv.version == "2.4.0") (
        pkgs.devenv.override {
          nixVersions = pkgs.nixVersions // {
            nixComponents_git = pkgs.nixVersions.nixComponents_2_35;
          };
        }
      );
    };
}
