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
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHGd04EwDYl0a0RAS16wbDI4K2cfHFM8guXXYZdH3XtX u0_a426@localhost #termux"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN6UbXeSlW/2jkIU9mQIN5xWElnFbA9tw0BfT072WXgR t440"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPFzKXBKbNZ+jr06UNKj0MHIzYw54CMP6suD8iTd7CxH ubritos@gmail.com #alpha"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ+8tggqG7gvN3aWLkS9fw7oeX/4mAUhn/zj3uiZx63H repparw@pi #pi (also GitHub auth key)"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPNDUcUqc2o35+mlAwD1G9hDr/v2eAylEMBAuBX3rYnl repparw@epsilon #epsilon"
    "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBP5UFWcpMK97zGDpjxs1pMefvvVE0ILnfg/PqqWe1EBIGJJWsXPQ+nf+01rxiqaAHq9gFYSsjdmeYgKUQGZD0fA3Sbracq+5XDc2FKRxNI51gDFOVHJJLKfZZaL84eENgQ== ubritos@gmail.com #alpha"
    "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBAhKCONQPL2AOqmwW9ivTav8qqTx5R1OG38oVrMI1MCQs2qXggCQAwYC3bNmJDjAMnEXyCPmPBOuLyRk23wdNMUCCAnFG13BBf9kMZDGza8mB3+esgYUdXeGP2tWr84GFA== repparw@pi #pi"
    "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBOEBQ9QxEdenafx6ML0Xjyzs1VcXMd+5C90uM/HWCJBm+8x2dF9ZhLxC47Xm3Yl0EzE3duYWQlEpjrDWfgA6FWykP0vN0ZvBwYb/5Aqgod+ox0nMluxyz+VMpm0Xke9L/g== repparw@epsilon #epsilon"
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
        external = {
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
            lib.genAttrs (lib.subtractLists (lib.attrNames fleet) (lib.attrNames hosts)) (_: {
              User = config.home.username;
            })
            // {
              "${lib.concatStringsSep " " fleetNames}" = {
                User = config.home.username;
                IdentityFile = "~/.ssh/id_mldsa44_ed25519";
                IdentitiesOnly = true;
                HostKeyAlgorithms = "ssh-mldsa44-ed25519";
                StrictHostKeyChecking = "yes";
                UpdateHostKeys = false;
              };
              "github.com" = external // {
                User = "git";
              };
              "gitlab.com" = external // {
                User = "git";
              };
              tv = external // {
                IdentityFile = [
                  "~/.ssh/id_ecdsa"
                  "~/.ssh/id_ed25519"
                ];
                HostName = "192.168.0.48";
                User = "root";
              };
            };
        };
      };
  };
}
