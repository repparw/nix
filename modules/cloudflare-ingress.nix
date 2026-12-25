{ inputs, lib, ... }:
let
  cfg = inputs.self.nixosConfigurations.epsilon.config.modules.services;
  ingressPolicy = import ./_services/ingress-policy.nix { inherit lib; } {
    inherit (cfg) definitions domain;
    serviceUrl = _: throw "the Cloudflare export does not use backend URLs";
  };
  inherit (ingressPolicy) tunnel;
in
{
  flake.cloudflareIngress = tunnel;

  perSystem =
    { pkgs, ... }:
    {
      checks.cloudflare-ingress-drift =
        let
          expected = pkgs.writeText "cloudflare-ingress.json" (builtins.toJSON tunnel);
          committed = ../infra/cloudflare/services.auto.tfvars.json;
        in
        pkgs.runCommandLocal "cloudflare-ingress-drift" { nativeBuildInputs = [ pkgs.jq ]; } ''
          jq -S . ${expected} > expected.json
          jq -S . ${committed} > committed.json
          if ! diff -u committed.json expected.json; then
            echo 'Regenerate: nix eval --json .#cloudflareIngress | jq -S . > infra/cloudflare/services.auto.tfvars.json' >&2
            exit 1
          fi
          touch "$out"
        '';
    };
}
