{
  lib,
  pkgs,
}:
let
  serviceAddress =
    cfg: hostConfig: name:
    let
      service = cfg.definitions.${name};
      localAddress = hostConfig.containers.${name}.localAddress or null;
    in
    if service.host != cfg.hostName then
      cfg.hostAddresses.${service.host}
    else if localAddress != null then
      localAddress
    else
      "127.0.0.1";
  serviceUrl =
    cfg: hostConfig: name:
    "http://${serviceAddress cfg hostConfig name}:${toString cfg.definitions.${name}.port}";

in
{
  inherit serviceAddress serviceUrl;

  mkDiscordNotify =
    channel:
    let
      python = pkgs.python3.withPackages (ps: [
        ps.hikari
        ps.python-dotenv
      ]);
    in
    pkgs.writeShellApplication {
      name = "discord-notify";
      text = ''
        exec ${lib.getExe python} -I ${./discord-notify.py} ${lib.escapeShellArg channel} "$@"
      '';
    };

  monitorSites =
    cfg: hostConfig:
    lib.mapAttrsToList
      (
        name: service:
        let
          browserUrl = "https://${service.hostname}.${cfg.domain}";
          checkUrl =
            if service.healthcheck != null then
              "${browserUrl}${service.healthcheck}"
            else if service.auth == "bypass" || (service.monitorThroughIngress or false) then
              browserUrl
            else
              serviceUrl cfg hostConfig name;
        in
        {
          title = name;
          url = browserUrl;
          check-url = checkUrl;
          timeout = "10s";
        }
        // lib.optionalAttrs (service.healthcheck == null) {
          alt-status-codes = [
            302
          ]
          ++ lib.optional (builtins.elem service.auth [
            "one_factor"
            "two_factor"
          ]) 401;
        }
      )
      (
        lib.filterAttrs (
          _: service: service.monitor && service.hostname != null && service.port != null
        ) cfg.definitions
      );

  mkContainer =
    {
      cfg,
      privateUsers ? null,
      bindMounts ? { },
      allowedDevices ? [ ],
      extraFlags ? [ ],
      forwardPorts ? [ ],
      serviceConfig ? { },
      extraConfig ? { },
      extraOptions ? { },
      imports ? [ ],
    }:
    {
      autoStart = true;
      privateNetwork = true;
      hostAddress = lib.mkDefault "${cfg.bridgePrefix}.1";
      inherit
        bindMounts
        allowedDevices
        extraFlags
        forwardPorts
        ;
      config =
        { pkgs, ... }@args:
        {
          inherit imports;
          config = lib.mkMerge [
            {
              services = serviceConfig;
              networking.useHostResolvConf = false;
              networking.nameservers = lib.mkDefault [ "${cfg.bridgePrefix}.1" ];
              system.stateVersion = "26.05";
            }
            (if builtins.isFunction extraConfig then extraConfig args else extraConfig)
          ];
        };
    }
    // lib.optionalAttrs (privateUsers != null) { inherit privateUsers; }
    // extraOptions;

  mkBackupJob =
    {
      name,
      description,
      backupDir,
      filePattern,
      createBackup,
      owner ? null,
      serviceConfig ? { },
    }:
    let
      pruneBackups = pkgs.writeShellApplication {
        name = "${name}-prune-backups";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.findutils
        ];
        text = ''
          set -euo pipefail
          cd "${backupDir}"
          find . -maxdepth 1 -type f -name '${filePattern}' -printf '%T@ %p\0' \
            | sort -z -rn \
            | tail -z -n +8 \
            | cut -z -d ' ' -f 2- \
            | xargs -0 -r rm -v
        '';
      };

      installBackupDir = lib.optionalAttrs (owner != null) {
        ExecStartPre = "+${lib.getExe' pkgs.coreutils "install"} -d -m 0750 -o ${owner} -g ${owner} ${backupDir}";
      };
    in
    {
      systemd.services."${name}-backup" = {
        description = "Create ${description} backup";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe createBackup;
          ExecStartPost = lib.getExe pruneBackups;
        }
        // installBackupDir
        // serviceConfig;
      };
    };
}
