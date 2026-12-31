{
  den,
  lib,
  ...
}:
let
  hosts = lib.concatMapAttrs (_system: machines: machines) den.hosts;
  fleet = lib.genAttrs [ "alpha" "pi" "epsilon" ] (
    name:
    let
      host = hosts.${name};
    in
    {
      hostNames = [
        name
        "${name}.tail7f236c.ts.net"
        host.serviceAddress
      ]
      ++ lib.optional (host ? lanAddress) host.lanAddress;
      publicKeyFile = ./ssh-host-keys/${name}.pub;
    }
  );
  authorizedKeys = [
    (lib.removeSuffix "\n" (builtins.readFile ./ssh-keys/alpha.pub))
    (lib.removeSuffix "\n" (builtins.readFile ./ssh-keys/pi.pub))
    (lib.removeSuffix "\n" (builtins.readFile ./ssh-keys/epsilon.pub))
    "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBHDwvxETN8kuXSH1gSqKPgoR0hq/xx61WQHML3VM7gile/+0sQa7K0Nl0GbHW1/hQIhTO++loHiiF0qOR2md7WLHxGyTn4Bc0SppsNzE7Wf0DD8f+uBbMgfPVHCMsNRC4A== #s23u (termius)"
  ];
in
{
  den.aspects.ssh = {
    # Crash delivery authenticates as root.
    provides.to-hosts.nixos = {
      users.users.root.openssh.authorizedKeys.keys = authorizedKeys;
      programs.ssh.knownHosts = fleet;
    };

    user = {
      openssh.authorizedKeys.keys = authorizedKeys;
    };

    homeManager =
      { config, ... }:
      let
        multiplexing = {
          ControlMaster = "auto";
          ControlPath = "~/.ssh/cm-%C";
          ControlPersist = "10m";
          ServerAliveInterval = 15;
          ServerAliveCountMax = 3;
        };
        external = multiplexing // {
          IdentityFile = "~/.ssh/id_ecdsa";
          IdentitiesOnly = true;
        };
        fleetNames = lib.concatMap (host: host.hostNames) (lib.attrValues fleet);
      in
      {
        programs.ssh = {
          enable = true;
          enableDefaultConfig = false;
          settings =
            lib.genAttrs (lib.subtractLists (lib.attrNames fleet) (lib.attrNames hosts)) (
              _:
              multiplexing
              // {
                User = config.home.username;
              }
            )
            // {
              "${lib.concatStringsSep " " fleetNames}" = multiplexing // {
                User = config.home.username;
                IdentityFile = "~/.ssh/id_mldsa44_ed25519";
                IdentitiesOnly = true;
                HostKeyAlgorithms = "ssh-mldsa44-ed25519";
                KexAlgorithms = [
                  "mlkem768x25519-sha256"
                  "sntrup761x25519-sha512"
                  "sntrup761x25519-sha512@openssh.com"
                ];
                StrictHostKeyChecking = "yes";
                UpdateHostKeys = false;
              };
              "github.com" = external // {
                User = "git";
              };
              "gitlab.com" = external // {
                User = "git";
                IdentityFile = "~/.ssh/id_mldsa44_ed25519";
              };
              tv = external // {
                HostName = "192.168.0.48";
                User = "root";
              };
            };
        };
      };
  };
}
