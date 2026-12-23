{
  inputs,
  ...
}:
{
  flake-file.inputs.sops-nix = {
    url = "github:Mic92/sops-nix";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  perSystem = { pkgs, ... }: {
    checks.sops-recipients =
      pkgs.runCommand "check-sops-recipients"
        { nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.pyyaml ])) ]; }
        ''
          python3 ${../_tests/sops-recipients.py} ${../../.sops.yaml} ${../../secrets}
          touch "$out"
        '';
  };

  den.aspects.secrets = {
    nixos =
      { lib, pkgs, ... }:
      {
        imports = [
          inputs.sops-nix.nixosModules.sops
        ];

        environment.systemPackages = [
          inputs.sops-nix.packages.${pkgs.stdenv.hostPlatform.system}.sops-import-keys-hook
        ];

        sops.age.keyFile = lib.mkDefault "/etc/sops/age/keys.txt";

        # sops-nix otherwise imports the OpenSSH host identity by default.
        sops.age.sshKeyPaths = [ ];
      };

    homeManager = { pkgs, ... }: {
      home.packages = [
        pkgs.age
        pkgs.sops
        pkgs.bitwarden-cli
      ];
    };
  };
}
