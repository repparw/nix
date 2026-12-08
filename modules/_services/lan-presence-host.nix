{ config, pkgs, ... }:
let
  presenceDir = "/var/lib/lan-presence";
  # nixpkgs reserves this GID for Home Assistant's hass group. The container
  # creates that group; the host needs it too so systemd can resolve Group=
  # and the container can read the snapshot through the shared bind mount.
  hassGid = toString config.ids.gids.hass;
in
{
  users.groups.hass.gid = config.ids.gids.hass;

  systemd.tmpfiles.rules = [ "d ${presenceDir} 0750 root ${hassGid} -" ];

  systemd.timers.lan-presence = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "30s";
      OnUnitActiveSec = "30s";
      AccuracySec = "1s";
    };
  };

  systemd.services.lan-presence = {
    after = [
      "network-online.target"
      "systemd-tmpfiles-setup.service"
    ];
    wants = [ "network-online.target" ];
    path = [
      pkgs.iproute2
      pkgs.arp-scan
    ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.python3}/bin/python3 ${./lan-presence}/scan.py";
      TimeoutStartSec = "60s";
      Group = "hass";
      UMask = "0027";
      CapabilityBoundingSet = [ "CAP_NET_RAW" ];
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ReadWritePaths = [ presenceDir ];
    };
  };
}
