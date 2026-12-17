{ pkgs }:
let
  package = pkgs.buildGoModule {
    pname = "cf-access-auth";
    version = "0.1.0";
    src = ./.;
    vendorHash = null;
    preCheck = ''
      go vet ./...
    '';
  };
in
{
  inherit package;
  check = package;
}
