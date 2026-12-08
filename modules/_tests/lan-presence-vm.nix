{ pkgs, ... }:
pkgs.testers.runNixOSTest {
  name = "lan-presence-host-group";
  nodes.pi =
    { lib, ... }:
    {
      imports = [ ../_services/lan-presence-host.nix ];
      # Replace the driver's default .1/.2 pair so the scan has one source
      # address and one gateway on the link.
      networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
        {
          address = "192.168.1.1";
          prefixLength = 24;
        }
      ];
      networking.defaultGateway = {
        address = "192.168.1.254";
        interface = "eth1";
      };
      networking.firewall.enable = false;
      environment.systemPackages = [ pkgs.util-linux ];
      system.stateVersion = "26.05";
    };
  nodes.gateway =
    { lib, ... }:
    {
      networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
        {
          address = "192.168.1.254";
          prefixLength = 24;
        }
      ];
      networking.firewall.enable = false;
      system.stateVersion = "26.05";
    };
  testScript = ''
    start_all()
    gateway.wait_for_unit("multi-user.target")
    pi.wait_for_unit("multi-user.target")

    # The host must define the same GID the container's hass user owns.
    pi.succeed("getent group hass")
    pi.succeed(
        "test \"$(getent group | "
        "awk -F: -v g=$(getent group hass | cut -d: -f3) '$3==g' | "
        "wc -l)\" = 1"
    )
    pi.succeed("stat -c '%G %a' /var/lib/lan-presence | grep -qx 'hass 750'")

    # Start the real host unit; with the missing group systemd exits 216/GROUP.
    pi.succeed("systemctl start lan-presence.service")
    pi.succeed("test -s /var/lib/lan-presence/snapshot.json")

    # The snapshot keeps the container's group read access under UMask=0027.
    pi.succeed("stat -c '%G %a' /var/lib/lan-presence/snapshot.json | grep -qx 'hass 640'")
    pi.succeed(
        "gid=$(getent group hass | cut -d: -f3); "
        "setpriv --reuid=$gid --regid=$gid --clear-groups "
        "cat /var/lib/lan-presence/snapshot.json >/dev/null"
    )
  '';
}
