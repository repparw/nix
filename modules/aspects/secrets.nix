{
  inputs,
  ...
}:
{
  flake-file.inputs.sops-nix = {
    url = "github:Mic92/sops-nix";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  den.aspects.secrets = {
    nixos =
      { config, pkgs, ... }:
      {
        imports = [
          inputs.sops-nix.nixosModules.sops
        ];

        environment.systemPackages = [
          inputs.sops-nix.packages.${pkgs.stdenv.hostPlatform.system}.sops-import-keys-hook
        ];

        # sops-nix otherwise imports the OpenSSH host identity by default.
        sops.age.sshKeyPaths =
          if config.sops.age.keyFile == null then [ "/etc/ssh/ssh_host_ed25519_key" ] else [ ];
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
