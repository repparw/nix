# Pilot for Smeagolworms4/claim-game-auto as an Epic-only alternative to
# free-games-claimer on the Pi. Upstream ships only an OCI image (Node.js +
# Playwright + bundled Chromium, linux/amd64 and linux/arm64), so it runs under
# podman via oci-containers instead of the usual declarative NixOS container.
#
# Deliberately disabled everywhere: no host includes this aspect, and even a
# host that includes it must set `modules.claim-game-auto.enable`. The pilot
# defaults keep it inert until a human decides otherwise:
#   - `dryRun = true`: detection only, nothing is claimed.
#   - `PROVIDERS = "epic"`: the existing GOG/Epic free-games-claimer jobs stay
#     the only production claimers; this pilot never touches GOG.
#   - `webhookUrlFile = null`: no Discord webhook, so no notifications.
# The web UI binds to loopback only; expose it through the edge only after
# setting WEB_USER/WEB_PASSWORD in the image environment.
{
  den,
  lib,
  ...
}:
{
  den.aspects.nixos-services.provides.claim-game-auto = {
    service-registry = {
      name = "claim-game-auto";
      definition = {
        auth = "bypass";
        container = true;
        backupRelativePath = "claim-game-auto";
      };
    };

    nixos =
      { config, pkgs, ... }:
      let
        cfg = config.modules.claim-game-auto;

        # Official release v1.2.1 (repo tag v1.2.1 -> commit a07986b6),
        # pinned to the registry manifest-list digest. The list carries
        # linux/amd64 and linux/arm64, so the same reference runs on the Pi.
        # The registry is spelled out: podman rejects the short name form.
        image = "docker.io/smeagolworms4/claim-game-auto@sha256:f860dc2c579e52b60a3094aff4ad39445a1a367eb03e32eef8e5d47d9683b3d3";
      in
      {
        options.modules.claim-game-auto = {
          enable = lib.mkEnableOption "claim-game-auto, the digest-pinned Epic-only claimer pilot (upstream OCI image under podman)";

          dryRun = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Upstream DRY_RUN: detect free games without confirming a claim.
              Keep true until the pilot is validated; flipping it to false also
              requires logging in to Epic through the web UI's VNC session.
            '';
          };

          country = lib.mkOption {
            type = lib.types.str;
            default = "US";
            description = "Store region used for offer detection (upstream defaults to FR).";
          };

          locale = lib.mkOption {
            type = lib.types.str;
            default = "en-US";
            description = "UI and notification language (upstream defaults to fr-FR).";
          };

          webPort = lib.mkOption {
            type = lib.types.port;
            default = 8091;
            description = "Host port for the web UI, bound to 127.0.0.1 only.";
          };

          webhookUrlFile = lib.mkOption {
            type = lib.types.nullOr lib.types.path;
            default = null;
            description = ''
              File read as container environment (must contain a
              DISCORD_WEBHOOK=https://... line), e.g. a sops-rendered secret.
              Left null, no Discord notifications are sent.
            '';
          };
        };

        config = lib.mkIf cfg.enable {
          virtualisation.oci-containers = {
            backend = "podman";
            containers.claim-game-auto = {
              inherit image;
              autoStart = true;
              environment = {
                PROVIDERS = "epic";
                DRY_RUN = if cfg.dryRun then "true" else "false";
                RUN_ON_START = "false";
                BROWSER = "chromium";
                HEADLESS = "true";
                LOCALE = cfg.locale;
                COUNTRY = cfg.country;
                TZ = if config.time.timeZone == null then "UTC" else config.time.timeZone;
                WEB_ENABLED = "true";
                WEB_PORT = "8080";
              };
              environmentFiles = lib.optionals (cfg.webhookUrlFile != null) [ cfg.webhookUrlFile ];
              ports = [ "127.0.0.1:${toString cfg.webPort}:8080" ];
              volumes = [ "${config.modules.services.configDir}/claim-game-auto:/data" ];
              extraOptions = [
                "--memory=3g"
                "--shm-size=1g"
                "--stop-timeout=45"
              ];
              # No podman-managed healthcheck: upstream's compose healthcheck
              # translated to --health-cmd hangs podman's healthcheck runner
              # (both the automatic systemd-run path and the explicit CLI)
              # under rootful podman, never reaching healthy or failing. The
              # web UI's /api/status endpoint is the health signal; the VM
              # check polls it from the host, and a future service probe can
              # do the same from outside the container.
            };
          };

          systemd.tmpfiles.rules = [
            "d ${config.modules.services.configDir}/claim-game-auto 0700 root root - -"
          ];
        };
      };
  };

  perSystem =
    { pkgs, ... }:
    {
      checks.claim-game-auto-vm = import ../../_tests/claim-game-auto-vm.nix { inherit pkgs; };
    };
}
