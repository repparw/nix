# Isolated VM smoke test for the claim-game-auto pilot: boots the real
# digest-pinned upstream image under podman, checks startup and health,
# verifies the Epic-only dry-run configuration at runtime, and proves the
# notification chain by sending the app's own test notification to a local
# Discord-shaped sink inside the VM. No Epic account, no claiming, and no
# traffic leaves the VM: the sink is a local HTTP listener and the store
# detection endpoints are never called.
{ pkgs, ... }:
let
  # The sink records the last POST body so the test can assert the Discord
  # payload shape ({ "content": ... }) the app sends to webhooks.
  discordSink =
    pkgs.writers.writePython3 "discord-sink"
      {
        libraries = [ ];
        flakeIgnore = [ ];
      }
      ''
        import json
        from http.server import BaseHTTPRequestHandler, HTTPServer


        class Sink(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", 0))
                body = self.rfile.read(length).decode()
                record = {"path": self.path, "body": body}
                with open("/run/discord-sink/last.json", "w") as f:
                    json.dump(record, f)
                self.send_response(204)
                self.end_headers()

            def log_message(self, *args):
                pass


        HTTPServer(("0.0.0.0", 9999), Sink).serve_forever()
      '';

  # Rootful podman bridges containers onto 10.88.0.0/16 with the VM host at
  # 10.88.0.1, so the container reaches the sink through the gateway.
  webhookEnv = pkgs.writeText "discord-webhook.env" ''
    DISCORD_WEBHOOK=http://10.88.0.1:9999/hook
  '';

  claimGameAutoModule =
    (import ../aspects/services/claim-game-auto.nix {
      den = null;
      lib = pkgs.lib;
    }).den.aspects.nixos-services.provides.claim-game-auto.nixos;

  # The pilot module reads `modules.services.configDir`; that option normally
  # arrives through the service-host policy, so the standalone VM imports its
  # definitions directly.
  serviceDefinitions = ../_services/service-definitions.nix;

  # The same pinned release as the module, but fetched by the fixed-output
  # pullImage derivation instead of a registry pull at runtime: the VM has no
  # usable registry DNS, and a hermetic load keeps the check deterministic.
  # The digest below is the pinned manifest list; skopeo resolves it to the
  # linux/amd64 instance, whose digest the test asserts after loading.
  imageArchive = pkgs.dockerTools.pullImage {
    imageName = "smeagolworms4/claim-game-auto";
    imageDigest = "sha256:f860dc2c579e52b60a3094aff4ad39445a1a367eb03e32eef8e5d47d9683b3d3";
    finalImageName = "smeagolworms4/claim-game-auto";
    finalImageTag = "v1.2.1";
    os = "linux";
    arch = "amd64";
    hash = "sha256-AXpXHqyerUCcZ8TAMoKRT3q+mTJI/1t/ITsbUH1MVRA=";
  };
in
pkgs.testers.runNixOSTest (
  { lib, ... }:
  {
    name = "claim-game-auto-vm";

    nodes.machine =
      { config, ... }:
      {
        imports = [
          claimGameAutoModule
          serviceDefinitions
        ];
        modules.claim-game-auto = {
          enable = true;
          dryRun = true;
          webhookUrlFile = webhookEnv;
        };

        # Same container as production; only the image source differs so the
        # check loads the pinned release from the Nix store instead of
        # pulling it from Docker Hub at runtime.
        virtualisation.oci-containers.containers.claim-game-auto = {
          image = lib.mkForce "smeagolworms4/claim-game-auto:v1.2.1";
          imageFile = imageArchive;
        };

        environment.systemPackages = with pkgs; [
          curl
          jq
        ];

        virtualisation = {
          memorySize = 6144;
          diskSize = 12288;
          cores = 4;
        };

        systemd.services.discord-sink = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            ExecStart = discordSink;
            RuntimeDirectory = "discord-sink";
            RuntimeDirectoryMode = "0755";
            DynamicUser = true;
          };
        };

        # The container reaches the sink through the podman bridge; without
        # this the default firewall drops the webhook POST.
        networking.firewall.interfaces."podman0".allowedTCPPorts = [ 9999 ];
      };

    testScript = ''
      import json

      machine.start()
      machine.wait_for_unit("multi-user.target")
      machine.wait_for_unit("discord-sink.service")

      with subtest("podman loads and starts the pinned image"):
          machine.wait_until_succeeds("podman inspect claim-game-auto", timeout=900)
          # A container image's ID is its config digest (podman prints it
          # without the sha256: prefix); 5901465a… is the config digest of
          # the linux/amd64 instance behind the pinned manifest list, so
          # equality ties the loaded image to release v1.2.1's content.
          image_id = machine.succeed(
              "podman image inspect smeagolworms4/claim-game-auto:v1.2.1 --format '{{.ID}}'"
          )
          assert image_id.strip() == "5901465a63b3f40359f6307a834b6b7c9268035223fb1543e3a288982a5ea35d", image_id

      with subtest("container is running and the web UI answers its status probe"):
          state = machine.succeed("podman inspect claim-game-auto --format '{{.State.Status}}'")
          assert state.strip() == "running", state
          # /api/status is the same endpoint upstream's compose healthcheck
          # polls; the test uses it directly because podman's own healthcheck
          # machinery hangs in this environment.
          machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8091/api/status", timeout=120)

      with subtest("runtime configuration is Epic-only dry-run"):
          env = machine.succeed("podman exec claim-game-auto env")
          assert "PROVIDERS=epic" in env, env
          assert "DRY_RUN=true" in env, env
          assert "BROWSER=chromium" in env, env
          status = machine.succeed("curl -fsS http://127.0.0.1:8091/api/status")
          parsed = json.loads(status)
          assert [p["name"] for p in parsed["providers"]] == ["epic"], parsed["providers"]
          assert parsed["dryRun"] is True, parsed["dryRun"]
          assert parsed["schedule"]["cron"], parsed["schedule"]

      with subtest("test notification reaches the local Discord-shaped sink"):
          result = machine.succeed("curl -fsS -X POST http://127.0.0.1:8091/api/notify/test")
          sent = json.loads(result)["sent"]
          assert "discord" in sent, result
          machine.wait_until_succeeds("test -s /run/discord-sink/last.json", timeout=30)
          payload = json.loads(machine.succeed("cat /run/discord-sink/last.json"))
          body = json.loads(payload["body"])
          assert payload["path"] == "/hook", payload
          assert body.get("content"), payload

      with subtest("nothing has been claimed under dry-run"):
          # Without an Epic login an actual claim is impossible; guard anyway
          # that no history entry records a claim (dry-run attempts carry
          # status "dry-run", the test notification "sent").
          out = machine.succeed(
              "cat /home/containers/config/claim-game-auto/history.json 2>/dev/null || echo '[]'"
          )
          entries = json.loads(out)
          claimed = [e for e in entries if e.get("status") in ("claimed", "owned")]
          assert claimed == [], claimed
    '';
  }
)
