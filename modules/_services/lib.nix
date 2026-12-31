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
    pkgs.writeShellApplication {
      name = "discord-notify";
      runtimeInputs = with pkgs; [
        curl
        jq
      ];
      text = ''
        if [[ $# != 2 || "$1" != post ]]; then
          echo "usage: discord-notify post <content>" >&2
          exit 2
        fi
        # shellcheck disable=SC1091
        source /run/secrets/hermes-env
        token="''${DISCORD_BOT_TOKEN:-}"
        token="''${token%$'\r'}"
        if [[ -z "$token" || "$token" == *[$'\r\n']* ]]; then
          echo "discord-notify: missing or invalid DISCORD_BOT_TOKEN" >&2
          exit 1
        fi
        channel=${lib.escapeShellArg channel}
        : "''${channel:?discord-notify: missing channel}"
        payload=$(jq -n --arg content "$2" '{content: $content}')
        curl -qfsS --max-time 15 --header @- --json "$payload" \
          "https://discord.com/api/v10/channels/$channel/messages" \
          <<< "Authorization: Bot $token" | jq -er '.id | strings | select(length > 0)'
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

  validContainerAddresses =
    prefix: containers:
    let
      addresses = lib.mapAttrsToList (_: c: c.localAddress) containers;
      valid = map (i: "${prefix}.${toString i}") (lib.range 2 254);
    in
    lib.allUnique addresses && lib.all (address: builtins.elem address valid) addresses;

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

  backupUnit =
    machine: unit:
    [
      "systemctl"
      "--wait"
    ]
    ++ lib.optional (machine != null) "--machine=${machine}"
    ++ [
      "start"
      unit
    ];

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
