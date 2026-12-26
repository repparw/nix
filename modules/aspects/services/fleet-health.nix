_: {
  den.aspects.nixos-services.provides.coredump-watch = {
    nixos =
      {
        options,
        config,
        pkgs,
        lib,
        ...
      }:
      let
        cfg = config.modules.coredump-watch;

        coredumpsScript = pkgs.writeShellApplication {
          name = "coredump-watch";
          runtimeInputs = [
            pkgs.python3
            pkgs.openssh
            pkgs.systemd
          ];
          text = ''
            exec python3 ${./coredump-watch/collector.py}
          '';
        };
      in
      {
        options.modules.coredump-watch = {
          enable = lib.mkEnableOption "coredump triage through Hermes (requires a persistent journal)";

          mute = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Executable basenames whose crashes are logged locally but never notified (known-noisy crashers)";
          };

          script = lib.mkOption {
            type = lib.types.package;
            readOnly = true;
            description = "coredump-watch package";
          };
        };

        config = {
          modules.coredump-watch.script = coredumpsScript;

          programs.ssh.knownHosts.hermes-crash-intake = lib.mkIf cfg.enable {
            hostNames = [ config.modules.services.hostAddresses.epsilon ];
            publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINE+UZW7+eImXJ4pM8P0onKRk9hNnEcJeBCpSv+GhPRy";
          };

          systemd.services.fleet-health-coredumps = lib.mkIf cfg.enable {
            description = "Queue new coredumps for Hermes investigation";
            after = [
              "network-online.target"
              "multi-user.target"
            ];
            wants = [ "network-online.target" ];
            environment = {
              HOSTNAME = config.networking.hostName;
              MUTE_JSON = builtins.toJSON cfg.mute;
              HERMES_TARGET = "root@${config.modules.services.hostAddresses.epsilon}";
              HERMES_SSH_IDENTITY = "/home/repparw/.ssh/id_ed25519";
            };
            serviceConfig = {
              Type = "oneshot";
              ExecStart = lib.getExe coredumpsScript;
              StateDirectory = "fleet-health";
            };
          };

          systemd.timers.fleet-health-coredumps = lib.mkIf cfg.enable {
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnCalendar = "*:0/15";
              Persistent = true;
            };
          };
        };
      };
  };

  den.aspects.nixos-services.provides.free-model-watch = {
    nixos =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        servicesLib = import ../../_services/lib.nix { inherit lib pkgs; };
        cfg = config.modules.free-model-watch;

        freeModelWatch = pkgs.writeShellApplication {
          name = "free-model-watch";
          runtimeInputs = with pkgs; [
            jq
            coreutils
            util-linux
            gnused
            (servicesLib.mkDiscordNotify config.modules.services.discordChannelId)
          ];
          text = builtins.readFile ./free-model-watch.sh;
        };
      in
      {
        options.modules.free-model-watch = {
          enable = lib.mkEnableOption "Discord notification when the OpenCode instance's free-model catalog changes";

          interval = lib.mkOption {
            type = lib.types.str;
            default = "*-*-* 00/2:17:00";
            description = "systemd OnCalendar for the free-model-watch timer";
          };
        };

        config = {
          systemd.services.free-model-watch = lib.mkIf cfg.enable {
            description = "Notify Discord when free-tier model catalogs change";
            after = [ "network-online.target" ];
            wants = [ "network-online.target" ];
            environment = {
              HOSTNAME = config.networking.hostName;
            };
            serviceConfig = {
              Type = "oneshot";
              # Keep Discord notification privileged for /run/secrets/hermes-env.
              NoNewPrivileges = true;
              ExecStart = lib.getExe freeModelWatch;
              StateDirectory = "free-model-watch";
            };
          };

          systemd.timers.free-model-watch = lib.mkIf cfg.enable {
            wantedBy = [ "timers.target" ];
            timerConfig = {
              OnCalendar = cfg.interval;
              Persistent = true;
            };
          };
        };
      };
  };
}
