{ den, lib, ... }:
{
  den.aspects.nixos-services.provides.automations = {
    service-registry = {
      name = "automations";
      definition = {
        auth = "bypass";
        backupRelativePath = "automations";
      };
    };

    nixos =
      { config, pkgs, ... }:
      let
        cfg = config.modules.services;
        stateDir = "${cfg.configDir}/automations";
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
        discord = servicesLib.mkDiscordNotify pkgs cfg.discordChannelId;
        watcher = import ./automations/_package.nix { inherit pkgs; };
      in
      {
        systemd.tmpfiles.rules = [ "d ${stateDir} 0750 root root - -" ];
        systemd.services.urlwatch = {
          description = "Check watched pages and deliver pending Discord reports";
          serviceConfig = {
            Type = "oneshot";
            UMask = "0077";
            ExecStart = "${lib.getExe watcher} ${watcher.urls} ${stateDir} ${lib.getExe discord}";
          };
        };
        systemd.timers.urlwatch = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "*-*-* 00/6:13:00";
            Persistent = true;
            RandomizedDelaySec = "5min";
          };
        };
      };
  };
}
